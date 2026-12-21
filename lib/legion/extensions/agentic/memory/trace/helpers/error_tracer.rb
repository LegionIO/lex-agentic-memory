# frozen_string_literal: true

require 'legion/logging'
require 'legion/logging/hooks'
require 'legion/extensions/agentic/memory/trace/runners/traces'
require 'legion/extensions/agentic/memory/settings'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            module ErrorTracer
              class << self
                include Legion::Logging::Helper

                def setup(**)
                  return if @active

                  Legion::Extensions::Agentic::Memory::Validation.error_tracer!(error_tracer: Legion::Extensions::Agentic::Memory.settings[:error_tracer])

                  @recent       = {}
                  @recent_mutex = ::Mutex.new
                  @runner       = Legion::Extensions::Agentic::Memory::Trace::Runners::Traces
                  @write_queue  = ::Queue.new
                  @worker       = ::Thread.new { drain_queue }
                  @worker.name  = 'legion-error-tracer'
                  register_logging_hooks
                  @active = true
                  register_shutdown_hook
                  log.info '[memory] ErrorTracer active — errors/fatals will become episodic traces'
                end

                def active?(**)
                  @active == true
                end

                def shutdown(**)
                  return unless @active

                  @active = false
                  @write_queue.push(:stop)
                  @worker.join(Legion::Extensions::Agentic::Memory.settings[:error_tracer][:shutdown_timeout])
                  log.info '[memory] ErrorTracer shut down'
                rescue ThreadError => e
                  handle_exception(e, level: :warn, operation: :memory_error_tracer_shutdown)
                end

                private

                def register_shutdown_hook
                  return if @shutdown_hook

                  @shutdown_hook = proc { shutdown }
                  at_exit(&@shutdown_hook)
                end

                def drain_queue
                  loop do
                    payload = @write_queue.pop
                    break if payload == :stop

                    # The runner flushes its public store exactly once.
                    @runner.store_trace(**payload)
                  rescue IOError, SystemCallError, Sequel::Error, Legion::JSON::ParseError => e
                    handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                     level: :warn, operation: :memory_error_trace_write)
                  end
                end

                def register_logging_hooks
                  unless @hooks_registered
                    Legion::Logging::Hooks.on_error { |message, _event| record_trace(message, :error) if active? }
                    Legion::Logging::Hooks.on_fatal { |message, _event| record_trace(message, :fatal) if active? }
                    @hooks_registered = true
                  end
                  Legion::Logging::Hooks.enable_hooks!
                end

                def tracing?
                  Thread.current[:error_tracer_active]
                end

                def record_trace(message, level)
                  return unless message.is_a?(String) && !message.empty?

                  # Guard against infinite recursion if downstream logging triggers error/fatal
                  return if tracing?

                  Thread.current[:error_tracer_active] = true
                  begin
                    policy = Legion::Extensions::Agentic::Memory.settings[:error_tracer]
                    Legion::Extensions::Agentic::Memory::Validation.error_tracer!(error_tracer: policy)
                    now = Time.now.utc
                    key = "#{level}:#{message[0, policy[:debounce_prefix_length]]}"

                    @recent_mutex.synchronize do
                      return if @recent[key] && (now - @recent[key]) < policy[:debounce_window]

                      @recent[key] = now
                      @recent.delete_if { |_, t| (now - t) > policy[:debounce_window] } if @recent.size > policy[:cleanup_threshold]
                    end

                    component = message.match(/\A\[([^\]]+)\]/)&.captures&.first || 'unknown'
                    valence   = level == :fatal ? policy[:fatal_valence] : policy[:error_valence]
                    intensity = level == :fatal ? policy[:fatal_intensity] : policy[:error_intensity]

                    @write_queue.push(
                      type:                :episodic,
                      content_payload:     message,
                      domain_tags:         ['error', component.downcase],
                      origin:              :direct_experience,
                      emotional_valence:   valence,
                      emotional_intensity: intensity,
                      unresolved:          true,
                      confidence:          policy[:confidence]
                    )
                  ensure
                    Thread.current[:error_tracer_active] = false
                  end
                rescue ThreadError, ClosedQueueError => e
                  handle_exception(e, level: :warn, operation: :memory_error_trace_queue)
                end
              end
            end
          end
        end
      end
    end
  end
end
