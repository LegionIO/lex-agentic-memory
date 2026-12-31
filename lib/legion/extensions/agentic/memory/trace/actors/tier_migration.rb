# frozen_string_literal: true

require 'legion/extensions/actors/every'
require 'legion/extensions/agentic/memory/settings'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Actor
            class TierMigration < Legion::Extensions::Actors::Every
              # Only local maintenance is needed. No task row or follow-on job.
              def runner_class(**)
                Legion::Extensions::Agentic::Memory::Trace::Runners::Consolidation
              end

              def runner_function(**)
                'migrate_tier'
              end

              def args(**) = { scheduled: true }

              def time(**)
                interval = Legion::Extensions::Agentic::Memory.settings[:trace][:tier_migration_interval]
                Legion::Extensions::Agentic::Memory::Validation.integer!(value: interval, name: 'trace.tier_migration_interval')
                interval
              end

              def run_now?(**)
                false
              end

              def use_runner?(**)
                false
              end

              def check_subtask?(**)
                false
              end

              def generate_task?(**)
                false
              end
            end
          end
        end
      end
    end
  end
end
