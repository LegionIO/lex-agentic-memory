# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/helpers/scoped_access'
require 'legion/extensions/agentic/memory/trace/quota'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Runners
            module Consolidation
              include Legion::Extensions::Agentic::Memory::Trace::Helpers::ScopedAccess

              def reinforce(trace_id:, store: nil, imprint_active: false, agent_id: nil, identity: nil, **)
                with_trace_store(agent_id: agent_id, identity: identity, store: store, write: true,
                                 selection: { trace_ids: [trace_id] }, failure: { found: false, reinforced: false }) do |backend|
                  trace = backend.trace(trace_id: trace_id)
                  next { found: false } unless visible_trace?(store: backend, trace: trace)
                  next { found: true, reinforced: false, reason: :firmware } if trace[:trace_type] == :firmware

                  new_strength = Legion::Extensions::Agentic::Memory::Trace::Helpers::Decay.compute_reinforcement(
                    current_strength: trace[:strength], imprint_active: imprint_active
                  )
                  trace[:strength] = new_strength
                  trace[:peak_strength] = [trace[:peak_strength], new_strength].max
                  trace[:last_reinforced] = Time.now.utc
                  trace[:reinforcement_count] += 1

                  backend.write_trace(trace: trace)
                  flush_public_store(store: backend, identity: identity, agent_id: agent_id)
                  { found: true, reinforced: true, trace_id: trace_id, new_strength: new_strength }
                end
              end

              def decay_cycle(store: nil, tick_count: nil, maintenance: true, **)
                unless maintenance
                  deferred = deferred_decay_summary(store || cached_default_store)
                  return { **deferred }
                end

                store ||= default_store
                policy = Legion::Extensions::Agentic::Memory::Helpers::Policy.trace
                decayed = 0
                pruned = 0
                total = store.count
                now = Time.now.utc

                store.all_traces.each do |trace|
                  next if trace[:base_decay_rate].zero?

                  age = tick_count || elapsed_ticks(trace: trace, now: now, interval: policy[:tick_interval])
                  new_strength = Legion::Extensions::Agentic::Memory::Trace::Helpers::Decay.compute_decay(
                    peak_strength:       trace[:peak_strength],
                    base_decay_rate:     trace[:base_decay_rate],
                    ticks_since_access:  age,
                    emotional_intensity: trace[:emotional_intensity],
                    policy:              policy
                  )

                  new_strength = [new_strength, trace[:strength]].min
                  if new_strength <= policy[:prune_threshold]
                    store.delete_trace(trace_id: trace[:trace_id])
                    pruned += 1
                  else
                    trace[:strength] = new_strength
                    trace[:last_decayed] = now
                    store.write_trace(trace: trace)
                    decayed += 1
                  end
                end

                persist_store(store) if decayed.positive? || pruned.positive?

                remaining = store.count
                summary = {
                  decayed:       decayed,
                  pruned:        pruned,
                  total:         total,
                  remaining:     remaining,
                  maintained_at: now
                }
                Legion::Extensions::Agentic::Memory::Trace.record_maintenance_summary(summary: summary.dup)

                log.debug("[memory] decay cycle: decayed=#{decayed} pruned=#{pruned}")
                summary
              end

              def migrate_tier(store: nil, **)
                store ||= default_store
                policy = Legion::Extensions::Agentic::Memory::Helpers::Policy.trace
                migrated = 0
                now = Time.now.utc

                store.all_traces.each do |trace|
                  new_tier = Legion::Extensions::Agentic::Memory::Trace::Helpers::Decay.compute_storage_tier(trace: trace, now: now, policy: policy)
                  next if trace[:storage_tier] == new_tier

                  trace[:storage_tier] = new_tier
                  store.write_trace(trace: trace)
                  migrated += 1
                end

                persist_store(store) if migrated.positive?
                log.debug("[memory] tier migration: migrated=#{migrated}")
                { migrated: migrated }
              end

              def hebbian_link(trace_id_a: nil, trace_id_b: nil, store: nil, agent_id: nil, identity: nil, **)
                return { linked: false, reason: :missing_trace_ids } if trace_id_a.nil? || trace_id_b.nil?

                ids = [trace_id_a, trace_id_b]
                with_trace_store(agent_id: agent_id, identity: identity, store: store, write: true,
                                 selection: { trace_ids: ids, links: true }, failure: { linked: false }) do |backend|
                  unless ids.uniq.size == 2 && ids.all? { |id| visible_trace?(store: backend, trace: backend.trace(trace_id: id)) }
                    next { success: false, linked: false, reason: :invalid_association }
                  end

                  recorded = backend.record_coactivation!(trace_id_a: trace_id_a, trace_id_b: trace_id_b)
                  next { success: false, linked: false, reason: :invalid_association } unless recorded

                  flush_public_store(store: backend, identity: identity, agent_id: agent_id)
                  { linked: true }
                end
              end

              def enforce_quota(store: nil, **)
                store ||= default_store
                quota = Legion::Extensions::Agentic::Memory::Trace::Quota.new
                quota.enforce!(store)
                persist_store(store)
                { success: true, within_limits: quota.within_limits?(store) }
              end

              def erase_by_type(type:, store: nil, agent_id: nil, identity: nil, **)
                with_trace_store(agent_id: agent_id, identity: identity, store: store, write: true,
                                 selection: { type: type }, failure: { erased: 0 }) do |backend|
                  if local_view?(store: backend)
                    ids = backend.all_traces.select { |trace| trace[:trace_type] == type.to_sym }.map { |trace| trace[:trace_id] }
                    count = backend.delete_many(trace_ids: ids)
                  else
                    traces = backend.traces_by_type(type: type.to_sym, min_strength: 0.0, limit: 100_000)
                    count = delete_visible_traces(store: backend, traces: traces)
                  end
                  flush_public_store(store: backend, agent_id: agent_id, identity: identity) if count.positive?
                  { erased: count, type: type.to_sym }
                end
              end

              def erase_by_agent(partition_id:, store: nil, agent_id: nil, identity: nil, **)
                with_trace_store(agent_id: agent_id, identity: identity, store: store, write: true, failure: { erased: 0 }) do |backend|
                  traces = backend.all_traces.select { |trace| trace[:partition_id] == partition_id }
                  count = delete_visible_traces(store: backend, traces: traces)
                  flush_public_store(store: backend, agent_id: agent_id, identity: identity) if count.positive?
                  { erased: count, partition_id: partition_id }
                end
              end

              private

              def elapsed_ticks(trace:, now:, interval:)
                last = Legion::Extensions::Agentic::Memory::Trace::Helpers::Decay.ensure_time(value: trace[:last_reinforced])
                [(now - last) / interval, 0].max
              end

              def delete_visible_traces(store:, traces:)
                ids = traces.filter_map { |trace| trace[:trace_id] if visible_trace?(store: store, trace: trace) }
                if local_view?(store: store)
                  store.delete_many(trace_ids: ids)
                else
                  ids.each { |id| store.delete_trace(trace_id: id) }
                  ids.size
                end
              end

              def deferred_decay_summary(store)
                summary = Legion::Extensions::Agentic::Memory::Trace.last_maintenance_summary || {}
                current_count = store ? store.count : 0

                {
                  decayed:       summary[:decayed] || 0,
                  pruned:        summary[:pruned] || 0,
                  total:         summary[:total] || current_count,
                  remaining:     summary[:remaining] || current_count,
                  maintained_at: summary[:maintained_at],
                  deferred:      true,
                  reason:        :background_decay_actor
                }
              end

              def persist_store(store)
                store.flush
              rescue Sequel::Error, IOError, Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_maintenance_flush)
              end

              def default_store
                @default_store || Legion::Extensions::Agentic::Memory::Trace.shared_store
              end

              def cached_default_store
                @default_store || Legion::Extensions::Agentic::Memory::Trace.cached_store
              end

              include Legion::Extensions::Helpers::Lex if defined?(Legion::Extensions::Helpers::Lex)
            end
          end
        end
      end
    end
  end
end
