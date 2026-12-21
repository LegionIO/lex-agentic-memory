# frozen_string_literal: true

require 'securerandom'
require 'time'
require 'legion/logging'
require 'legion/extensions/agentic/memory/trace'
require 'legion/extensions/agentic/memory/consolidation/helpers/extractor'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Consolidation
          module PreCompact
            class << self
              include Legion::Logging::Helper

              def before_compact(session:, agent_id: nil, store: nil, apollo: nil, **)
                agent_id = Legion::Extensions::Agentic::Memory.settings[:agent_id] if agent_id.nil?
                Legion::Extensions::Agentic::Memory::Validation.identifier!(value: agent_id, name: :agent_id)
                summary = Legion::Extensions::Agentic::Memory::Consolidation::Helpers::Extractor.extract(session)
                saved = persist_summary(summary, session: session, agent_id: agent_id, store: store)
                promote_summary(summary, agent_id: agent_id, apollo: apollo)

                { success: true, agent_id: agent_id, saved: saved, summary: summary }
              rescue IOError, Sequel::Error, SystemCallError, Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_pre_compact)
                { success: false, reason: :error }
              end

              private

              def persist_summary(summary, session:, agent_id:, store:)
                memory_store = store || Legion::Extensions::Agentic::Memory::Trace.shared_store
                return 0 unless store || memory_store.partition_id == agent_id.to_s

                saved = 0
                summary.each do |category, entries|
                  entries.each do |entry|
                    trace = trace_for(category, entry, session: session, agent_id: agent_id)
                    saved += 1 if memory_store.write_trace(trace: trace) == trace[:trace_id]
                  end
                end
                memory_store.flush
                saved
              end

              def promote_summary(summary, agent_id:, apollo:)
                writer = apollo || (Legion::Apollo if defined?(Legion::Apollo))
                return unless writer.respond_to?(:ingest)

                summary.each do |category, entries|
                  entries.each do |entry|
                    writer.ingest(
                      content:        entry,
                      tags:           ['pre_compact', category.to_s, "agent:#{agent_id}"],
                      source_channel: 'memory_pre_compact'
                    )
                  end
                end
              rescue IOError, Sequel::Error, SystemCallError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_pre_compact_apollo)
              end

              def trace_for(category, entry, session:, agent_id:)
                Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.new_trace(
                  type:            :semantic,
                  content_payload: {
                    category:   category,
                    text:       entry,
                    session_id: session_id(session),
                    saved_at:   Time.now.utc.iso8601
                  },
                  domain_tags:     ['pre_compact', category.to_s],
                  source_agent_id: agent_id,
                  partition_id:    agent_id
                )
              end

              def session_id(session)
                return session.id if session.respond_to?(:id)
                return session[:id] if session.is_a?(Hash) && session.key?(:id)
                return session['id'] if session.is_a?(Hash)

                SecureRandom.uuid
              end
            end
          end
        end
      end
    end
  end
end
