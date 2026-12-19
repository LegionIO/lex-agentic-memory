# frozen_string_literal: true

require 'legion/logging'
require 'legion/extensions/agentic/memory/helpers/policy'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module BatchDecay
            class << self
              include Legion::Logging::Helper

              def apply!(agent_id: nil, rate: nil, min_confidence: nil, **)
                overrides = { rate: rate, min_confidence: min_confidence }.compact
                policy = Legion::Extensions::Agentic::Memory::Helpers::Policy.batch_decay(**overrides)
                rate = policy[:rate]
                min_confidence = policy[:min_confidence]
                return { updated: 0, evicted: 0 } unless db_ready?

                conn = Legion::Data.connection
                ds = conn[Legion::Extensions::Agentic::Memory::Trace::PersistentStore::TABLE]
                ds = ds.where(agent_id: agent_id) if agent_id

                updated = ds.where { confidence > min_confidence }
                            .update(confidence: Sequel[:confidence] * rate)

                evicted = ds.where { confidence <= min_confidence }.delete

                { updated: updated, evicted: evicted }
              end

              private

              def db_ready?
                defined?(Legion::Data) && Legion::Data.connection&.table_exists?(Legion::Extensions::Agentic::Memory::Trace::PersistentStore::TABLE)
              rescue StandardError => e
                log.warn("[memory] db_ready? rescued: #{e.class}: #{e.message}")
                false
              end
            end
          end
        end
      end
    end
  end
end
