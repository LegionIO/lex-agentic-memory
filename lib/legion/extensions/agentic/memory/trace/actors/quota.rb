# frozen_string_literal: true

require 'legion/extensions/actors/every'
require 'legion/extensions/agentic/memory/settings'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Actor
            class Quota < Legion::Extensions::Actors::Every
              # Only local maintenance is needed. No task row or follow-on job.
              def runner_class(**) = Legion::Extensions::Agentic::Memory::Trace::Runners::Consolidation
              def runner_function(**) = 'enforce_quota'
              def args(**) = { scheduled: true }
              def use_runner?(**) = false
              def check_subtask?(**) = false
              def generate_task?(**) = false

              def time(**)
                interval = Legion::Extensions::Agentic::Memory.settings[:quota][:interval_seconds]
                Legion::Extensions::Agentic::Memory::Validation.integer!(value: interval, name: 'quota.interval_seconds')
                interval
              end
            end
          end
        end
      end
    end
  end
end
