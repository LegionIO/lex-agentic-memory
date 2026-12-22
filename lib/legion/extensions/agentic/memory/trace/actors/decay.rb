# frozen_string_literal: true

require 'legion/extensions/actors/every'
require 'legion/extensions/agentic/memory/settings'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Actor
            class Decay < Legion::Extensions::Actors::Every
              # This timer runs maintenance locally and must forward its explicit
              # maintenance argument without creating a task or a subtask chain.
              def runner_class(**)
                Legion::Extensions::Agentic::Memory::Trace::Runners::Consolidation
              end

              def runner_function(**)
                'decay_cycle'
              end

              def args(**)
                { maintenance: true, scheduled: true }
              end

              def time(**)
                trace = Legion::Extensions::Agentic::Memory.settings[:trace]
                Legion::Extensions::Agentic::Memory::Validation.trace!(trace: trace)
                trace[:tick_interval]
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
