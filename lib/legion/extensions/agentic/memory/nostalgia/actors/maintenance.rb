# frozen_string_literal: true

require 'legion/extensions/agentic/memory/settings'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Nostalgia
          module Actor
            class Maintenance < Legion::Extensions::Actors::Every
              def runner_class = Runners::Recall
              def runner_function = 'age_memories'

              def time(**)
                interval = Legion::Extensions::Agentic::Memory.settings[:interval_seconds][:nostalgia]
                Legion::Extensions::Agentic::Memory::Validation.integer!(value: interval, name: 'interval_seconds.nostalgia')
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
