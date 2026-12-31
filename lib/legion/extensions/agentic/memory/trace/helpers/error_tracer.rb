# frozen_string_literal: true

require 'legion/logging'
require 'legion/logging/hooks'
require 'legion/extensions/agentic/memory/trace/helpers/error_store'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            # Hooks only aggregate structured technical labels. The existing
            # local maintenance actor owns the bounded writes.
            module ErrorTracer
              @lock = Mutex.new

              class << self
                include Legion::Logging::Helper

                def setup(**)
                  return if active?

                  # Opening the store probes its SQLite schema. Reserve this
                  # lifecycle step without holding the hook lock over a query.
                  with_drain do
                    return if active?

                    config = Legion::Extensions::Agentic::Memory.settings
                    Legion::Extensions::Agentic::Memory::Validation.error_tracer!(error_tracer: config[:error_tracer])
                    store = Legion::Extensions::Agentic::Memory::Trace::Helpers::ErrorStore.new(config: config)
                    register_logging_hooks
                    @lock.synchronize do
                      @store = store
                      @pending = {}
                      @dropped = 0
                      @last_flush = nil
                      @closing = false
                      @active = true
                    end
                  end
                end

                def active?(**)
                  @active == true
                end

                def status(**)
                  @lock.synchronize do
                    { active: active?, pending: @pending&.size.to_i, dropped: @dropped.to_i, last_flush_at: @last_flush }
                  end
                end

                def recent(**)
                  with_drain do
                    config = Legion::Extensions::Agentic::Memory.settings
                    Legion::Extensions::Agentic::Memory::Validation.error_tracer!(error_tracer: config[:error_tracer])
                    return { success: false, reason: :unavailable } unless active? && @store.current?(config: config) && @store.persistent?

                    { success: true, faults: @store.recent(limit: config[:error_tracer][:cleanup_threshold]) }
                  end
                rescue IOError, SystemCallError, Sequel::Error, Legion::JSON::ParseError => e
                  without_recursion do
                    handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                     level: :warn, operation: :memory_error_trace_read, error_class: e.class.name)
                  end
                  { success: false, durable: false, reason: :persistence_failed }
                end

                def recover(fault_id:, count:, **)
                  with_drain do
                    config = Legion::Extensions::Agentic::Memory.settings
                    return { success: false, reason: :unavailable } unless active? && @store.persistent? && @store.current?(config: config)
                    return { success: false, reason: :pending } if @lock.synchronize { @pending.key?(fault_id) }

                    { success: @store.recover(fault_id: fault_id, count: count) }
                  end
                rescue IOError, SystemCallError, Sequel::Error, Legion::JSON::ParseError => e
                  without_recursion do
                    handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                     level: :warn, operation: :memory_error_trace_recover, error_class: e.class.name)
                  end
                  { success: false, durable: false, reason: :persistence_failed }
                end

                def flush!(force: true, **)
                  with_drain do
                    return { success: true, flushed: 0 } unless active?

                    config = Legion::Extensions::Agentic::Memory.settings
                    Legion::Extensions::Agentic::Memory::Validation.error_tracer!(error_tracer: config[:error_tracer])
                    if !force && @last_flush && Time.now.to_i - @last_flush < config[:error_tracer][:debounce_window]
                      return { success: true, flushed: 0, deferred: true }
                    end

                    flush_batch(config: config)
                  end
                end

                def shutdown(**)
                  with_drain do
                    return { success: true, flushed: 0 } unless active?

                    config = Legion::Extensions::Agentic::Memory.settings
                    Legion::Extensions::Agentic::Memory::Validation.error_tracer!(error_tracer: config[:error_tracer])
                    remaining = close_pending
                    total = 0
                    remaining.times do
                      result = flush_batch(config: config)
                      break unless result.is_a?(Hash)
                      return result.merge(flushed: total, pending: remaining) unless result[:success]

                      pending = @lock.synchronize { @pending.size }
                      break unless pending < remaining

                      total += result[:flushed]
                      remaining = pending
                      break if remaining.zero?
                    end
                    return { success: false, durable: false, reason: :incomplete_drain, flushed: total, pending: remaining } if remaining.positive?

                    @active = false
                    { success: true, flushed: total, durable: @store.persistent? && @dropped.zero?, dropped: @dropped }
                  end
                end

                private

                def close_pending
                  @lock.synchronize do
                    @closing = true
                    # An intentionally memory-only installation cannot persist
                    # its counters. Report the discarded occurrences explicitly.
                    unless @store.persistent?
                      @dropped += @pending.values.sum { |row| row[:count] }
                      @pending.clear
                    end
                    @pending.size
                  end
                end

                # Reserve one operation without holding the hook lock during
                # SQLite I/O. A concurrent shutdown can retry the same batch.
                def with_drain
                  acquired = @lock.synchronize do
                    next false if @draining

                    @draining = true
                  end
                  return { success: false, reason: :busy } unless acquired

                  yield
                ensure
                  @lock.synchronize { @draining = false } if acquired
                end

                def register_logging_hooks
                  unless @hooks_registered
                    Legion::Logging::Hooks.on_error { |_message, event| record_trace(level: :error, event: event) }
                    Legion::Logging::Hooks.on_fatal { |_message, event| record_trace(level: :fatal, event: event) }
                    @hooks_registered = true
                  end
                  Legion::Logging::Hooks.enable_hooks!
                end

                def record_trace(level:, event:)
                  return unless active? && event.is_a?(Hash)

                  store = @store
                  without_recursion do
                    config = Legion::Extensions::Agentic::Memory.settings
                    Legion::Extensions::Agentic::Memory::Validation.error_tracer!(error_tracer: config[:error_tracer])
                    policy = config[:error_tracer]
                    fields = technical_fields(level: level, event: event, limit: policy[:debounce_prefix_length])
                    id = store.key(fields: fields)
                    now = Time.now.to_i
                    @lock.synchronize do
                      next if @closing || !store.equal?(@store)

                      prior = @pending[id]
                      if !@store.current?(config: config) || (!prior && @pending.size >= policy[:cleanup_threshold])
                        @dropped += 1
                        next
                      end

                      @pending[id] = fields.merge(first_at: prior&.fetch(:first_at) || now, last_at: now, count: prior&.fetch(:count).to_i + 1)
                    end
                  end
                end

                def technical_fields(level:, event:, limit:)
                  exception = event[:exception].is_a?(Hash) ? event[:exception][:class] : nil
                  function = event[:caller].is_a?(Hash) ? event[:caller][:function] : nil
                  {
                    level:       level.to_s,
                    fault_class: label(event[:exception_class] || exception, limit),
                    operation:   label(event[:operation] || function, limit),
                    component:   label(event[:gem_name] || event[:lex] || event[:component_type], limit)
                  }
                end

                def label(value, limit)
                  return 'unknown' unless value.is_a?(Symbol) || value.is_a?(String)

                  name = value.to_s
                  return 'unknown' unless name.bytesize <= limit && name.ascii_only? && name.match?(/\A[a-zA-Z_][a-zA-Z0-9_.:-]*[!?]?\z/)

                  name.dup.freeze
                end

                def flush_batch(config:)
                  policy = config[:trace]
                  Legion::Extensions::Agentic::Memory::Validation.trace!(trace: policy)
                  entries = @lock.synchronize { @pending.first(policy[:local_batch_size]).to_h }
                  return { success: true, flushed: 0, processed: 0, durable: @store.persistent? } if entries.empty? || !@store.persistent?

                  without_recursion do
                    result = @store.persist(entries: entries, config: config)
                    return { success: false, durable: false, reason: :incomplete_drain } unless result.is_a?(Hash) && result[:processed] == entries.size

                    acknowledge(entries: entries, dropped: result[:dropped])
                    { success: true, processed: entries.size, flushed: entries.size - result[:rejected],
                      dropped: result[:dropped], durable: result[:dropped].zero? }
                  end
                rescue IOError, SystemCallError, Sequel::Error, Legion::JSON::ParseError => e
                  without_recursion do
                    handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                     level: :warn, operation: :memory_error_trace_write, error_class: e.class.name)
                  end
                  { success: false, durable: false, reason: :persistence_failed }
                end

                # A hook may add an occurrence during the write. Acknowledge
                # only the count included in the committed batch.
                def acknowledge(entries:, dropped:)
                  @lock.synchronize do
                    entries.each do |id, saved|
                      current = @pending.delete(id)
                      remaining = current[:count] - saved[:count]
                      @pending[id] = current.merge(count: remaining) if remaining.positive?
                    end
                    @last_flush = Time.now.to_i
                    @dropped += dropped
                  end
                end

                def without_recursion
                  return if Thread.current[:error_tracer_active]

                  begin
                    Thread.current[:error_tracer_active] = true
                    yield
                  ensure
                    Thread.current[:error_tracer_active] = false
                  end
                end
              end
            end
          end
        end
      end
    end
  end
end
