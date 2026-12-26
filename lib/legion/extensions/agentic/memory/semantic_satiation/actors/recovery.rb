# frozen_string_literal: true

require 'legion/extensions/agentic/memory/settings'

module Legion
  module Extensions
    module Agentic
      module Memory
        module SemanticSatiation
          module Actor
            class Recovery < Legion::Extensions::Actors::Every
              def runner_class = Runners::SemanticSatiation
              def runner_function = 'recover'

              def time(**)
                interval = Legion::Extensions::Agentic::Memory.settings[:interval_seconds][:semantic_satiation]
                Legion::Extensions::Agentic::Memory::Validation.integer!(value: interval, name: 'interval_seconds.semantic_satiation')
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
