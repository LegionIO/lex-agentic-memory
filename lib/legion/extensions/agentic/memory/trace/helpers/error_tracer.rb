# frozen_string_literal: true

require 'legion/logging'
require 'legion/extensions/agentic/memory/helpers/policy'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            module ErrorTracer
              ERROR_VALENCE   = -0.6
              ERROR_INTENSITY = 0.7
              FATAL_VALENCE   = -0.8
              FATAL_INTENSITY = 0.9

              class << self
                include Legion::Logging::Helper

                def setup
                  return if @active

                  Legion::Extensions::Agentic::Memory::Helpers::Policy.error_tracer

                  @recent       = {}
                  @recent_mutex = ::Mutex.new
                  @runner       = Object.new.extend(Legion::Extensions::Agentic::Memory::Trace::Runners::Traces)
                  @write_queue  = ::Queue.new
                  @worker       = ::Thread.new { drain_queue }
                  @worker.name  = 'legion-error-tracer'
                  wrap_logging_methods
                  @active = true
                  register_shutdown_hook
                  log.info '[memory] ErrorTracer active — errors/fatals will become episodic traces'
                end

                def active?
                  @active == true
                end

                # Gracefully shut down the background worker and unregister the at_exit hook.
                def shutdown
                  return unless @active

                  @write_queue&.push(:stop)
                  @worker&.join(5) # wait up to 5 seconds for clean exit
                  @active = false
                  log.info '[memory] ErrorTracer shut down'
                rescue StandardError => e
                  log.warn "[memory] ErrorTracer shutdown failed: #{e.class}: #{e.message}"
                  @active = false
                end

                private

                def register_shutdown_hook
                  @shutdown_hook = proc { ErrorTracer.shutdown }
                  at_exit(&@shutdown_hook)
                end

                def drain_queue
                  loop do
                    payload = @write_queue.pop
                    break if payload == :stop

                    @runner.store_trace(**payload)
                    store = @runner.send(:default_store)
                    store.flush if store.respond_to?(:flush)
                  rescue StandardError => e
                    log.warn "[memory] ErrorTracer drain_queue write failed: #{e.class}: #{e.message}"
                  end
                end

                def wrap_logging_methods
                  original_error = Legion::Logging.method(:error)
                  original_fatal = Legion::Logging.method(:fatal)

                  Legion::Logging.define_singleton_method(:error) do |message = nil, &block|
                    message = block.call if message.nil? && block
                    original_error.call(message)
                    ErrorTracer.send(:record_trace, message, :error) if message.is_a?(String) && !ErrorTracer.send(:tracing?)
                  end

                  Legion::Logging.define_singleton_method(:fatal) do |message = nil, &block|
                    message = block.call if message.nil? && block
                    original_fatal.call(message)
                    ErrorTracer.send(:record_trace, message, :fatal) if message.is_a?(String) && !ErrorTracer.send(:tracing?)
                  end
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
                    policy = Legion::Extensions::Agentic::Memory::Helpers::Policy.error_tracer
                    now = Time.now.utc
                    key = "#{level}:#{message[0..100]}"

                    @recent_mutex.synchronize do
                      return if @recent[key] && (now - @recent[key]) < policy[:debounce_window]

                      @recent[key] = now
                      @recent.delete_if { |_, t| (now - t) > policy[:debounce_window] } if @recent.size > policy[:cleanup_threshold]
                    end

                    component = message.match(/\A\[([^\]]+)\]/)&.captures&.first || 'unknown'
                    valence   = level == :fatal ? FATAL_VALENCE : ERROR_VALENCE
                    intensity = level == :fatal ? FATAL_INTENSITY : ERROR_INTENSITY

                    @write_queue.push(
                      type:                :episodic,
                      content_payload:     message,
                      domain_tags:         ['error', component.downcase],
                      origin:              :direct_experience,
                      emotional_valence:   valence,
                      emotional_intensity: intensity,
                      unresolved:          true,
                      confidence:          0.9
                    )
                  ensure
                    Thread.current[:error_tracer_active] = false
                  end
                rescue StandardError => e
                  log.warn "[memory] ErrorTracer record_trace failed: #{e.class}: #{e.message}"
                end
              end
            end
          end
        end
      end
    end
  end
end
