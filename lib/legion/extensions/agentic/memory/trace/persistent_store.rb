# frozen_string_literal: true

require 'legion/data'
require 'legion/data/helper'
require 'legion/json'
require 'legion/extensions/agentic/memory/settings'
require 'legion/extensions/agentic/memory/trace/storage_error'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          class PersistentStore
            include Legion::Data::Helper

            def initialize(agent_id:, tenant_id: Legion::Extensions::Agentic::Memory.settings[:tenant_id], **)
              @agent_id = agent_id.to_s.dup.freeze
              @tenant_id = tenant_id.to_s.dup.freeze unless tenant_id.nil?
            end

            def write(trace_type:, content:, associations: {},
                      confidence: Legion::Extensions::Agentic::Memory.settings[:persistent_store][:default_confidence], **)
              return nil unless db_ready?

              Legion::Extensions::Agentic::Memory::Validation.number!(value: confidence, name: 'persistent_store.confidence', range: 0..1)
              Legion::Data::Model::Memory::Trace.insert(
                agent_id:     @agent_id,
                tenant_id:    @tenant_id,
                trace_type:   trace_type.to_s,
                content:      content.is_a?(String) ? content : Legion::JSON.dump(content),
                associations: Legion::JSON.dump(associations),
                confidence:   confidence,
                created_at:   Time.now,
                accessed_at:  Time.now
              )
            end

            def read(trace_type: nil, limit: Legion::Extensions::Agentic::Memory.settings[:persistent_store][:default_limit],
                     min_confidence: Legion::Extensions::Agentic::Memory.settings[:persistent_store][:min_confidence], **)
              return [] unless db_ready?

              Legion::Extensions::Agentic::Memory::Validation.integer!(value: limit, name: 'persistent_store.limit', range: 0..)
              Legion::Extensions::Agentic::Memory::Validation.number!(value: min_confidence, name: 'persistent_store.min_confidence', range: 0..1)
              return [] if limit.zero?

              ds = Legion::Data::Model::Memory::Trace.where(agent_id: @agent_id, tenant_id: @tenant_id, trace_id: nil)
              ds = ds.where(trace_type: trace_type.to_s) if trace_type
              ds = ds.where { confidence >= min_confidence }
              ds.order(Sequel.desc(:accessed_at)).limit(limit).map(&:values)
            end

            def touch(id, **)
              return unless db_ready?

              Legion::Data::Model::Memory::Trace
                .where(id: id, agent_id: @agent_id, tenant_id: @tenant_id, trace_id: nil)
                .update(accessed_at: Time.now)
            end

            def count(**)
              return 0 unless db_ready?

              Legion::Data::Model::Memory::Trace.where(agent_id: @agent_id, tenant_id: @tenant_id, trace_id: nil).count
            end

            def total_bytes(**)
              return 0 unless db_ready?

              Legion::Data::Model::Memory::Trace
                .where(agent_id: @agent_id, tenant_id: @tenant_id, trace_id: nil)
                .sum(Sequel.function(:length, :content)) || 0
            end

            def delete_lowest_confidence(count: 1, **)
              return 0 unless db_ready?

              ids = Legion::Data::Model::Memory::Trace
                    .where(agent_id: @agent_id, tenant_id: @tenant_id, trace_id: nil)
                    .order(:confidence)
                    .limit(count)
                    .select(:id)
              Legion::Data::Model::Memory::Trace.where(id: ids, agent_id: @agent_id, tenant_id: @tenant_id, trace_id: nil).delete
            end

            def delete_least_recently_used(count: 1, **)
              return 0 unless db_ready?

              ids = Legion::Data::Model::Memory::Trace
                    .where(agent_id: @agent_id, tenant_id: @tenant_id, trace_id: nil)
                    .order(:accessed_at)
                    .limit(count)
                    .select(:id)
              Legion::Data::Model::Memory::Trace.where(id: ids, agent_id: @agent_id, tenant_id: @tenant_id, trace_id: nil).delete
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
                               level: :warn, operation: :memory_persistent_readiness)
              false
            end
          end
        end
      end
    end
  end
end
