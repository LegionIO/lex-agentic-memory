# frozen_string_literal: true

require 'legion/extensions/actors/every'
require 'legion/extensions/agentic/memory/settings'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Episodic
          module Actor
            class Decay < Legion::Extensions::Actors::Every
              def runner_class
                Legion::Extensions::Agentic::Memory::Episodic::Runners::EpisodicBuffer
              end

              def runner_function
                'update_episodic_buffer'
              end

              def time(**)
                interval = Legion::Extensions::Agentic::Memory.settings[:interval_seconds][:episodic]
                Legion::Extensions::Agentic::Memory::Validation.integer!(value: interval, name: 'interval_seconds.episodic')
                interval
              end

              def run_now?
                false
              end

              def use_runner?
                false
              end

              def check_subtask?
                false
              end

              def generate_task?
                false
              end
            end
          end
        end
      end
    end
  end
end
