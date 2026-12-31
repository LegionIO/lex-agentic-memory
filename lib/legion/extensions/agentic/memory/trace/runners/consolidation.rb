# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/helpers/scoped_access'
require 'legion/extensions/agentic/memory/trace/helpers/error_tracer'
require 'legion/extensions/agentic/memory/trace/quota'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Runners
            module Consolidation
              extend self
              include Legion::Extensions::Agentic::Memory::Trace::Helpers::ScopedAccess

              def reinforce(trace_id:, store: nil, imprint_active: false, agent_id: nil, identity: nil, **)
                result = with_trace_store(agent_id: agent_id, identity: identity, store: store, write: true,
                                          selection: { trace_ids: [trace_id] }, failure: { found: false, reinforced: false }) do |backend|
                  trace = backend.trace(trace_id: trace_id)
                  next { found: false } unless visible_trace?(store: backend, trace: trace)
                  next { found: true, reinforced: false, reason: :firmware } if trace[:trace_type] == :firmware

                  new_strength = Legion::Extensions::Agentic::Memory::Trace::Helpers::Decay.compute_reinforcement(
                    current_strength: trace[:strength], imprint_active: imprint_active
                  )
                  trace = trace.merge(strength: new_strength, peak_strength: [trace[:peak_strength], new_strength].max,
                                      last_reinforced: Time.now.utc, reinforcement_count: trace[:reinforcement_count] + 1)

                  next { success: false, found: true, reinforced: false, reason: :persistence_failed } unless backend.write_trace(trace: trace) == trace_id

                  flush_public_store(store: backend, identity: identity, agent_id: agent_id)
                  { found: true, reinforced: true, trace_id: trace_id, new_strength: new_strength }
                end
                log.debug { "[memory] operation=reinforce found=#{result[:found]} reinforced=#{result[:reinforced]} reason=#{result[:reason] || :none}" }
                result
              end

              def decay_cycle(store: nil, tick_count: nil, maintenance: true, scheduled: false, **)
                publish = store.nil? && @default_store.nil?
                unless maintenance
                  deferred = deferred_decay_summary(store || cached_default_store, shared: publish)
                  return { **deferred }
                end

                return { **scheduled_pass(kind: :decay, store: store || @default_store) } if scheduled

                decay_pass(store: store || default_store, publish: publish, tick_count: tick_count, prune: true)
              end

              def decay_pass(store:, publish:, tick_count:, prune:)
                policy = Legion::Extensions::Agentic::Memory.settings[:trace]
                Legion::Extensions::Agentic::Memory::Validation.trace!(trace: policy)
                Legion::Extensions::Agentic::Memory::Trace::Helpers::ErrorTracer.flush!(force: false) if publish && !Legion::Settings[:client][:shutting_down]
                decayed = 0
                pruned = 0
                total = maintenance_count(store)
                now = Time.now.utc.freeze

                traces = store.all_traces
                publish &&= traces.size == total
                traces.each_slice(policy[:local_batch_size]) do |batch|
                  if Legion::Settings[:client][:shutting_down]
                    return { deferred: true, reason: :shutting_down, decayed: decayed, pruned: pruned, total: total, remaining: store.count }
                  end

                  counts = decay_batch(store: store, batch: batch, now: now, tick_count: tick_count, policy: policy, prune: prune)
                  publish &&= batch.all? { |row| row[:partition_id].to_s == store.partition_id }
                  decayed += counts[:updated]
                  pruned += counts[:removed]
                  Thread.pass
                end

                remaining = maintenance_count(store)
                summary = {
                  decayed:       decayed,
                  pruned:        pruned,
                  total:         total,
                  remaining:     remaining,
                  maintained_at: Time.now.utc
                }
                if publish && !Legion::Settings[:client][:shutting_down]
                  Legion::Extensions::Agentic::Memory::Trace.record_maintenance_summary(summary: summary, store: store)
                end

                log.debug do
                  "[memory] operation=decay scheduled=false examined=#{traces.size} decayed=#{decayed} pruned=#{pruned} retained=#{remaining}"
                end
                summary
              end
              private :decay_pass

              def migrate_tier(store: nil, scheduled: false, **)
                return { **scheduled_pass(kind: :tier, store: store || @default_store) } if scheduled

                store ||= default_store
                policy = Legion::Extensions::Agentic::Memory.settings[:trace]
                Legion::Extensions::Agentic::Memory::Validation.trace!(trace: policy)
                migrated = 0
                now = Time.now.utc

                store.all_traces.each_slice(policy[:local_batch_size]) do |batch|
                  return { deferred: true, reason: :shutting_down, migrated: migrated } if Legion::Settings[:client][:shutting_down]

                  counts = maintain_batch(store: store, batch: batch) do |trace|
                    tier_change(trace: trace, now: now, policy: policy)
                  end
                  migrated += counts[:updated]
                  Thread.pass
                end
                log.debug { "[memory] operation=tier scheduled=false migrated=#{migrated}" }
                { migrated: migrated }
              end

              def hebbian_link(trace_id_a: nil, trace_id_b: nil, store: nil, agent_id: nil, identity: nil, **)
                if trace_id_a.nil? || trace_id_b.nil?
                  log.debug('[memory] operation=hebbian_link linked=false reason=missing_trace_ids')
                  return { linked: false, reason: :missing_trace_ids }
                end

                ids = [trace_id_a, trace_id_b]
                result = with_trace_store(agent_id: agent_id, identity: identity, store: store, write: true,
                                          selection: { trace_ids: ids, links: true }, failure: { linked: false }) do |backend|
                  unless ids.uniq.size == 2 && ids.all? { |id| visible_trace?(store: backend, trace: backend.trace(trace_id: id)) }
                    next { success: false, linked: false, reason: :invalid_association }
                  end

                  recorded = backend.record_coactivation!(trace_id_a: trace_id_a, trace_id_b: trace_id_b)
                  next { success: false, linked: false, reason: :invalid_association } unless recorded

                  flush_public_store(store: backend, identity: identity, agent_id: agent_id)
                  { linked: true }
                end
                log.debug { "[memory] operation=hebbian_link linked=#{result[:linked]} reason=#{result[:reason] || :none}" }
                result
              end

              def enforce_quota(store: nil, scheduled: false, agent_id: nil, identity: nil, **)
                if scheduled
                  started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
                  log.debug { "[memory] event=start scheduled=true operation=quota source=#{store || @default_store ? :provided : :configured}" }
                end
                result = quota_pass(store: store, scheduled: scheduled, agent_id: agent_id, identity: identity)
                if scheduled
                  elapsed = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(3)
                  status = quota_status(result: result)
                  reason = result[:reason] || (status == :pending ? :batch_limit : :none)
                  outcome = "[memory] event=finish scheduled=true operation=quota status=#{status} reason=#{reason} " \
                            "evicted=#{result.fetch(:evicted, 0)} within_limits=#{result.fetch(:within_limits, :unknown)} elapsed_ms=#{elapsed}"
                  if status == :blocked || reason == :storage_unavailable
                    log.warn(outcome)
                  elsif status == :pending || result[:evicted].to_i.positive?
                    log.info(outcome)
                  else
                    log.debug(outcome)
                  end
                end
                result
              rescue Sequel::Error, IOError, SystemCallError, Legion::JSON::ParseError,
                     Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict => e
                elapsed = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(3) if started
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_quota, error_class: e.class.name,
                                 scheduled: scheduled, elapsed_ms: elapsed, reason: :persistence_failed)
                { success: false, reason: :persistence_failed, within_limits: false }
              end

              def quota_pass(store:, scheduled:, agent_id:, identity:)
                return { deferred: true, reason: :shutting_down, evicted: 0 } if Legion::Settings[:client][:shutting_down]

                store ||= quota_store(scheduled: scheduled)
                return { deferred: true, reason: :storage_unavailable, evicted: 0 } unless store

                if !agent_id.nil? || !identity.nil?
                  scope = Legion::Extensions::Agentic::Memory::Trace.local_scope(agent_id: agent_id, identity: identity)
                  return { success: false, reason: :scope_mismatch } unless scope.valid? && store_matches?(store: store, scope: scope)
                elsif local_view?(store: store) && store.identity
                  return { success: false, reason: :identity_required }
                end

                quota = Legion::Extensions::Agentic::Memory::Trace::Quota.new
                trace = Legion::Extensions::Agentic::Memory.settings[:trace]
                Legion::Extensions::Agentic::Memory::Validation.trace!(trace: trace)
                result = if local_view?(store: store)
                           store.enforce_trace_limit!(quota: quota, batch_size: trace[:local_batch_size], scheduled: scheduled)
                         else
                           enforce_shared_quota(store: store, quota: quota, limit: scheduled ? trace[:local_batch_size] : nil)
                         end
                return { **result } if result[:deferred]
                return { **result, deferred: true, reason: :shutting_down } if Legion::Settings[:client][:shutting_down]

                quota_result(result: result, scheduled: scheduled, batch_size: trace[:local_batch_size])
              end
              private :quota_pass

              def erase_by_type(type:, store: nil, agent_id: nil, identity: nil, **)
                result = with_trace_store(agent_id: agent_id, identity: identity, store: store, write: true,
                                          selection: { type: type }, failure: { erased: 0 }) do |backend|
                  if local_view?(store: backend)
                    ids = backend.all_traces.select { |trace| trace[:trace_type] == type.to_sym }.map { |trace| trace[:trace_id] }
                    count = backend.delete_many(trace_ids: ids)
                  else
                    traces = backend.all_traces.select { |trace| trace[:trace_type] == type.to_sym }
                    count = delete_visible_traces(store: backend, traces: traces)
                  end
                  flush_public_store(store: backend, agent_id: agent_id, identity: identity) if count.positive?
                  { erased: count, type: type.to_sym }
                end
                log.info { "[memory] operation=erase_by_type erased=#{result[:erased]} reason=#{result[:reason] || :none}" }
                result
              end

              def erase_by_agent(partition_id:, store: nil, agent_id: nil, identity: nil, **)
                result = with_trace_store(agent_id: agent_id, identity: identity, store: store, write: true, failure: { erased: 0 }) do |backend|
                  traces = backend.all_traces.select { |trace| trace[:partition_id] == partition_id }
                  count = delete_visible_traces(store: backend, traces: traces)
                  flush_public_store(store: backend, agent_id: agent_id, identity: identity) if count.positive?
                  { erased: count, partition_id: partition_id }
                end
                log.info { "[memory] operation=erase_by_agent erased=#{result[:erased]} reason=#{result[:reason] || :none}" }
                result
              end

              private

              def quota_status(result:)
                if result[:deferred]
                  :deferred
                elsif result[:success] == false
                  :blocked
                else
                  result[:within_limits] ? :complete : :pending
                end
              end

              def quota_store(scheduled:)
                scheduled && !@default_store ? Legion::Extensions::Agentic::Memory::Trace.scheduled_quota_store : default_store
              end

              def scheduled_pass(kind:, store:)
                started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
                log.debug { "[memory] event=start scheduled=true operation=#{kind} source=#{store ? :provided : :configured}" }
                if Legion::Settings[:client][:shutting_down]
                  elapsed = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(3)
                  log.debug { "[memory] event=finish scheduled=true operation=#{kind} status=deferred reason=shutting_down examined=0 elapsed_ms=#{elapsed}" }
                  return { deferred: true, reason: :shutting_down }
                end

                policy = Legion::Extensions::Agentic::Memory.settings[:trace]
                now = Time.now.utc.freeze
                Legion::Extensions::Agentic::Memory::Trace::Helpers::ErrorTracer.flush!(force: false) if !store && kind == :decay
                result = Legion::Extensions::Agentic::Memory::Trace.scheduled_maintenance(kind: kind, store: store) do |trace, prune|
                  if kind == :decay
                    decay_change(trace: trace, now: now, policy: policy, prune: prune)
                  else
                    tier_change(trace: trace, now: now, policy: policy)
                  end
                end
                # ScheduledMaintenance emits a single summary across the
                # selected partitions. Only admission failures bypass it.
                if %i[storage_unavailable shutting_down].include?(result[:reason])
                  elapsed = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(3)
                  log.warn("[memory] event=finish scheduled=true operation=#{kind} status=deferred reason=#{result[:reason]} examined=0 elapsed_ms=#{elapsed}")
                end
                result
              rescue StandardError => e
                elapsed = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(3)
                handle_exception(e, level: :error, handled: false, operation: :memory_scheduled_maintenance, kind: kind, elapsed_ms: elapsed)
                raise
              end

              def maintenance_count(store)
                store.is_a?(Legion::Extensions::Agentic::Memory::Trace::Helpers::PostgresStore) ? store.quota_count : store.count
              end

              def decay_batch(store:, batch:, now:, tick_count:, policy:, prune:, **)
                maintain_batch(store: store, batch: batch) do |trace|
                  decay_change(trace: trace, now: now, policy: policy, prune: prune, tick_count: tick_count)
                end
              end

              def tier_change(trace:, now:, policy:)
                tier = Legion::Extensions::Agentic::Memory::Trace::Helpers::Decay.compute_storage_tier(trace: trace, now: now, policy: policy)
                { storage_tier: tier } unless trace[:storage_tier] == tier
              end

              def decay_change(trace:, now:, policy:, prune:, tick_count: nil)
                return if trace[:base_decay_rate].zero?

                strength = decayed_strength(trace: trace, tick_count: tick_count, now: now, policy: policy)
                prune && strength <= policy[:prune_threshold] ? :prune : { strength: strength, last_decayed: now }
              end

              def maintain_batch(store:, batch:, **, &update)
                return { **store.maintain_batch(traces: batch, &update) } if local_view?(store: store)

                expired = []
                updates = batch.count do |trace|
                  delta = yield(trace)
                  next false unless delta

                  if delta == :prune
                    expired << trace
                    next false
                  end
                  raise IOError, 'maintenance write not acknowledged' unless store.write_trace(trace: trace.merge(delta)) == trace[:trace_id]

                  true
                end
                removed = expired.empty? ? 0 : delete_visible_traces(store: store, traces: expired)
                raise IOError, 'maintenance deletion not acknowledged' unless removed == expired.size
                raise IOError, 'maintenance flush failed' if (updates.positive? || removed.positive?) && store.flush == false

                { updated: updates, removed: removed }
              rescue Sequel::Error, IOError, Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict => e
                raise Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e), cause: nil
              end

              def decayed_strength(trace:, now:, tick_count:, policy:, **)
                age = tick_count || elapsed_ticks(trace: trace, now: now, interval: policy[:tick_interval])
                strength = Legion::Extensions::Agentic::Memory::Trace::Helpers::Decay.compute_decay(
                  peak_strength:       trace[:peak_strength],
                  base_decay_rate:     trace[:base_decay_rate],
                  ticks_since_access:  age,
                  emotional_intensity: trace[:emotional_intensity],
                  policy:              policy
                )
                [strength, trace[:strength]].min
              end

              def elapsed_ticks(trace:, now:, interval:)
                last = Legion::Extensions::Agentic::Memory::Trace::Helpers::Decay.ensure_time(value: trace[:last_reinforced])
                [(now - last) / interval, 0].max
              end

              def delete_visible_traces(store:, traces:)
                ids = traces.filter_map { |trace| trace[:trace_id] if visible_trace?(store: store, trace: trace) }
                if local_view?(store: store)
                  store.delete_many(trace_ids: ids)
                else
                  ids.count { |id| store.delete_trace(trace_id: id) == 1 }
                end
              end

              def deferred_decay_summary(store, shared:)
                summary = shared && Legion::Extensions::Agentic::Memory::Trace.last_maintenance_summary
                summary ||= {}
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

              def enforce_shared_quota(store:, quota:, limit:)
                removed = quota.enforce!(store: store, limit: limit)
                raise IOError, 'quota flush failed' if store.flush == false

                { evicted: removed, within_limits: quota.within_limits?(store: store) }
              end

              def quota_result(result:, scheduled:, batch_size:)
                return { **result, success: true } if result[:within_limits] || (scheduled && result[:evicted] == batch_size)

                { **result, success: false, reason: :quota_blocked }
              end

              def cached_default_store
                @default_store || Legion::Extensions::Agentic::Memory::Trace.cached_store
              end
            end
          end
        end
      end
    end
  end
end
