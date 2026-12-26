# frozen_string_literal: true

require 'legion/extensions/agentic/memory/settings'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Archaeology
          module Actor
            class Decay < Legion::Extensions::Actors::Every
              def runner_class = Runners::CognitiveArchaeology
              def runner_function = 'decay_all'

              def time(**)
                interval = Legion::Extensions::Agentic::Memory.settings[:interval_seconds][:archaeology]
                Legion::Extensions::Agentic::Memory::Validation.integer!(value: interval, name: 'interval_seconds.archaeology')
                interval
              end

              def use_runner? = false
              def check_subtask? = false
              def generate_task? = false
            end
          end
        end
      end
    end
  end
end
