# frozen_string_literal: true

require 'legion/extensions/agentic/memory/settings'

module Legion
  module Extensions
    module Agentic
      module Memory
        module SourceMonitoring
          module Actor
            class Decay < Legion::Extensions::Actors::Every
              def time(**)
                interval = Legion::Extensions::Agentic::Memory.settings[:interval_seconds][:source_monitoring]
                Legion::Extensions::Agentic::Memory::Validation.integer!(value: interval, name: 'interval_seconds.source_monitoring')
                interval
              end

              def use_runner?
                false
              end

              def runner_function
                :update_source_monitoring
              end

              def runner_class
                Legion::Extensions::Agentic::Memory::SourceMonitoring::Runners::SourceMonitoring
              end
            end
          end
        end
      end
    end
  end
end
