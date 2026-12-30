# frozen_string_literal: true

require 'time'
require 'digest/sha2'
require 'legion/json'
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
                entries = Legion::Extensions::Agentic::Memory::Consolidation::Helpers::Extractor.extract(session, with_sources: true)
                saved = persist_summary(entries, session: session, agent_id: agent_id, store: store)
                return { success: false, reason: :persistence_failed, saved: 0, summary: summary } if saved == false

                promote_summary(entries, agent_id: agent_id, apollo: apollo)

                { success: true, agent_id: agent_id, saved: saved, summary: summary, sources: entries }
              rescue IOError, Sequel::Error, SystemCallError, Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_pre_compact)
                { success: false, reason: :persistence_failed, saved: 0 }
              end

              private

              def persist_summary(summary, session:, agent_id:, store:)
                traces = summary.flat_map do |category, entries|
                  entries.map { |entry| trace_for(category, entry, session: session, agent_id: agent_id) }
                end
                memory_store = store || Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(
                  partition_id: agent_id, selection: { trace_ids: traces.map { |trace| trace[:trace_id] }, shared: true }
                )
                pending = traces.reject do |trace|
                  next false unless session_id(session)

                  stored = memory_store.trace(trace_id: trace[:trace_id])
                  next false unless stored

                  unless stored[:origin] == :derived_summary && stored[:source_agent_id].to_s == trace[:source_agent_id].to_s &&
                         stored[:content_payload].except(:saved_at) == trace[:content_payload].except(:saved_at)
                    return false
                  end

                  true
                end
                pending.each do |trace|
                  return false unless memory_store.write_trace(trace: trace) == trace[:trace_id]
                end
                unless flush_summary(store: memory_store)
                  log.warn '[memory] operation=memory_pre_compact status=persistence_failed reason=flush_unacknowledged'
                  return false
                end

                pending.size
              end

              def flush_summary(store:)
                return false unless store.flush == true

                !store.is_a?(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store) || !store.pending_changes?
              end

              def promote_summary(summary, agent_id:, apollo:)
                if apollo.nil?
                  log.info '[memory] operation=memory_pre_compact_apollo status=not_requested reason=no_writer'
                  return
                end
                unless apollo.respond_to?(:ingest)
                  log.warn '[memory] operation=memory_pre_compact_apollo status=unavailable reason=unsupported_writer'
                  return
                end

                summary.each do |category, entries|
                  entries.each do |entry|
                    apollo.ingest(
                      content:        entry[:text],
                      tags:           ['pre_compact', category.to_s, "agent:#{agent_id}"],
                      source_channel: 'memory_pre_compact',
                      is_inference:   true,
                      context:        { origin: 'derived_summary', is_inference: true }
                    )
                  end
                end
              rescue IOError, Sequel::Error, SystemCallError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_pre_compact_apollo)
              end

              def trace_for(category, entry, session:, agent_id:)
                original_session = session_id(session)
                trace = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.new_trace(
                  type:            :semantic,
                  content_payload: {
                    category:    category.to_s,
                    text:        entry[:text],
                    session_id:  original_session,
                    basis:       entry[:basis],
                    occurred_at: entry[:occurred_at],
                    speaker:     entry[:speaker],
                    saved_at:    Time.now.utc.iso8601
                  }.merge(entry.slice(:role)),
                  domain_tags:     ['pre_compact', category.to_s],
                  source_agent_id: agent_id,
                  partition_id:    agent_id,
                  origin:          :derived_summary
                )
                if original_session
                  trace[:trace_id] = Digest::SHA256.hexdigest(Legion::JSON.dump(
                                                                ['pre_compact', agent_id.to_s, original_session, category.to_s, entry[:basis], entry[:text]]
                                                              ))
                end
                trace
              end

              def session_id(session)
                return session.id if session.respond_to?(:id)
                return session[:id] if session.is_a?(Hash) && session.key?(:id)
                return session['id'] if session.is_a?(Hash)

                nil
              end
            end
          end
        end
      end
    end
  end
end
