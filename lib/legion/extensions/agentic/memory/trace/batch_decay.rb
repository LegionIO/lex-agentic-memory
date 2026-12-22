# frozen_string_literal: true

require 'legion/data'
require 'legion/data/helper'
require 'legion/extensions/agentic/memory/trace/storage_error'
require 'legion/extensions/agentic/memory/settings'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module BatchDecay
            class << self
              include Legion::Data::Helper

              def apply!(agent_id: nil, tenant_id: Legion::Extensions::Agentic::Memory.settings[:tenant_id],
                         rate: Legion::Extensions::Agentic::Memory.settings[:batch_decay][:rate],
                         min_confidence: Legion::Extensions::Agentic::Memory.settings[:batch_decay][:min_confidence], **)
                Legion::Extensions::Agentic::Memory::Validation.batch_decay!(
                  batch_decay: { rate: rate, min_confidence: min_confidence, interval_hours: Legion::Extensions::Agentic::Memory.settings[:batch_decay][:interval_hours] }
                )
                return { updated: 0, evicted: 0 } unless db_ready?

                rows = Legion::Data::Model::Memory::Trace.where(tenant_id: tenant_id).exclude(trace_type: 'firmware')
                rows = rows.where(agent_id: agent_id) if agent_id
                Legion::Data::Model::Memory::Trace.db.transaction do
                  updated = rows.where { confidence > min_confidence }.update(confidence: Sequel[:confidence] * rate)
                  evicted = rows.where { confidence <= min_confidence }.delete
                  { updated: updated, evicted: evicted }
                end
              end

              private

              def db_ready?
                connection = data_connection
                return false unless connection && data_connected?

                require 'legion/data/models/memory/trace'
                return false unless Legion::Data::Model::Memory::Trace.db.equal?(connection)

                Legion::Data::Model::Memory::Trace.db.transaction(savepoint: :only) do
                  Legion::Data::Model::Memory::Trace.select(:trace_id, :tenant_id).columns!
                end
                true
              rescue Sequel::Error, IOError, SystemCallError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_batch_readiness)
                false
              end
            end
          end
        end
      end
    end
  end
end
