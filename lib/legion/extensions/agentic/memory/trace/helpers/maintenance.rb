# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/helpers/local_persistence'
require 'legion/extensions/agentic/memory/trace/quota'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            # Maintenance never commits an ordinary caller's pending edits.
            # Each slice releases both the store mutex and the SQLite writer.
            module Maintenance
              # The timer drains one batch. An explicit call can finish the
              # original backlog but cannot chase concurrent inserts forever.
              def enforce_trace_limit!(quota:, batch_size:, scheduled:, **)
                raise ArgumentError, 'quota requires a complete store view' unless @selection.empty?
                return enforce_memory_limit!(quota: quota, limit: scheduled ? batch_size : nil) unless @local_db

                rows = @scope.rows(db: maintenance_database)
                budget = scheduled ? batch_size : [rows.count - quota.max_traces, 0].max
                removed = 0
                while budget.positive?
                  break if Legion::Settings[:client][:shutting_down]

                  limit = [budget, batch_size].min
                  budget -= limit
                  count = evict_local_batch!(rows: rows, quota: quota, limit: limit)
                  removed += count
                  break if count < limit

                  Thread.pass if budget.positive?
                end
                pending = @mutex.synchronize { @dirty_trace_ids.count { |id| !@persisted_trace_rows.key?(id) } }
                remaining = quota.max_traces - pending
                { evicted: removed, within_limits: remaining >= 0 && rows.select(:id).limit(1, remaining).empty? }
              end

              def maintain_batch(traces:, **)
                @mutex.synchronize do
                  changes = {}
                  traces.each do |trace|
                    id = trace.fetch(:trace_id)
                    next unless @traces[id].equal?(trace)
                    next if @local_db && @dirty_trace_ids.include?(id)

                    delta = yield trace
                    changes[id] = delta if delta
                  end
                  next { updated: 0, removed: 0 } if changes.empty?

                  persist_maintenance!(changes: changes) if @local_db
                  apply_maintenance!(changes: changes)
                end
              end

              private

              def enforce_memory_limit!(quota:, limit:)
                @mutex.synchronize do
                  traces = @traces.values.select { |trace| trace[:partition_id].to_s == @partition_id }
                  excess = traces.size - quota.max_traces
                  victims = Legion::Extensions::Agentic::Memory::Trace::Quota.candidates(
                    traces: traces, count: limit ? [limit, excess].min : excess, eviction: quota.eviction
                  )
                  remove_traces!(ids: victims.to_set { |trace| trace[:trace_id] }) unless victims.empty?
                  { evicted: victims.size, within_limits: excess <= victims.size }
                end
              end

              def evict_local_batch!(rows:, quota:, limit:)
                @mutex.synchronize do
                  db = maintenance_database
                  references = {}
                  ids = db.transaction(mode: :immediate) do
                    # Count and select in the same reservation. Another store
                    # can change the oldest trace or the overage between ticks.
                    target = quota.max_traces + @deleted_trace_ids.size
                    excess = rows.select(:id).limit(target + limit).from_self.count - target
                    next [] unless excess.positive?

                    batch = local_quota_ids(rows: rows, eviction: quota.eviction, count: excess)
                    persist_deletes(db: db, rows: rows, trace_ids: batch, batch_size: limit, changes: references)
                    batch
                  end
                  @persisted_trace_rows.merge!(references)
                  ids.each { |id| @persisted_trace_rows.delete(id) }
                  remove_traces!(ids: ids.to_set) unless ids.empty?
                  ids.size
                end
              end

              def local_quota_ids(rows:, eviction:, count:)
                protected_ids = @dirty_trace_ids | @deleted_trace_ids
                @pending_links.each_key { |pair| protected_ids.merge(pair) }
                eligible = rows.exclude(trace_type: 'firmware')
                eligible = eligible.exclude(trace_id: protected_ids.to_a) unless protected_ids.empty?
                order = eviction == :lru ? reinforcement_order(db: rows.db) : [Sequel.function(:coalesce, :confidence, 0.0)]
                eligible.order(*order, :trace_id).limit(count).select_map(:trace_id)
              end

              # Legacy SQLite rows use local wall time, newer rows carry an
              # offset. Compare whole seconds and fractions separately because
              # SQLite's date functions round away sub-millisecond differences.
              def reinforcement_order(db:)
                stamp = Sequel.function(:coalesce, :last_reinforced, Time.at(0).utc.iso8601(6))
                whole = Sequel.function(:substr, stamp, 1, 19)
                zone = Sequel.function(:substr, stamp, -6)
                fraction = Sequel.function(:substr, stamp, 20, 7)
                utc = Sequel.function(:strftime, '%s', whole)
                local = db.timezone == :utc ? utc : Sequel.function(:strftime, '%s', whole, 'utc')
                offset = Sequel.function(:strftime, '%s', Sequel.join([whole, zone]))
                seconds = Sequel.case([[Sequel.like(stamp, '%Z'), utc], [Sequel.like(zone, '+__:__', '-__:__'), offset]], local)
                subseconds = Sequel.case([[Sequel.like(fraction, '.%'), Sequel.cast(fraction, Float)]], 0)
                [Sequel.cast(seconds, Integer), subseconds]
              end

              def maintenance_database
                db = Legion::Extensions::Agentic::Memory::Trace.local_database
                unless @local_db.equal?(db) && !db.in_transaction?
                  raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict,
                        'maintenance requires the original idle connection'
                end

                db
              end

              def persist_maintenance!(changes:)
                db = maintenance_database
                references = {}
                rows = @scope.rows(db: db)
                db.transaction(mode: :immediate) do
                  # Recheck ownership, reinforcement and deletion under write reservation.
                  filter_stale!(rows: rows, changes: changes)
                  expired = changes.select { |_, change| change == :prune }.keys
                  persist_deletes(db: db, rows: rows, trace_ids: expired, batch_size: changes.size, changes: references) unless expired.empty?
                  updates = changes.except(*expired)
                  write_maintenance!(rows: rows, updates: updates) unless updates.empty?
                end
                @persisted_trace_rows.merge!(references)
              end

              def filter_stale!(rows:, changes:)
                fields = %i[strength peak_strength emotional_intensity base_decay_rate reinforcement_count storage_tier]
                valid = {}
                # SQLite can resolve the partition and row IDs together. An
                # IN list of external trace IDs may scan the whole partition.
                ids = changes.keys.map { |id| @persisted_trace_rows.fetch(id).fetch(:id) }
                rows.where(id: ids).select(
                  :id, :trace_id, *fields, Sequel.cast(:last_reinforced, String).as(:reinforced),
                  Sequel.cast(:last_decayed, String).as(:decayed), Sequel.cast(:created_at, String).as(:created)
                ).each do |row|
                  id = row[:trace_id]
                  prior = @persisted_trace_rows[id]
                  next unless prior && prior[:id] == row[:id] && fields.all? { |field| prior[field] == row[field] }
                  next unless prior[:last_reinforced] == row[:reinforced] && prior[:last_decayed] == row[:decayed] && prior[:created_at] == row[:created]

                  valid[id] = true
                end
                changes.keep_if { |id, _| valid.key?(id) }
              end

              def write_maintenance!(rows:, updates:)
                # A sweep changes either tiers or decay fields, never payloads.
                updates = updates.transform_keys { |id| @persisted_trace_rows.fetch(id).fetch(:id) }
                values = if updates.values.first.key?(:storage_tier)
                           tiers = updates.transform_values { |change| change.fetch(:storage_tier).to_s }
                           { storage_tier: Sequel.case(tiers, Sequel[:storage_tier], Sequel[:id]) }
                         else
                           strengths = updates.transform_values { |change| change.fetch(:strength) }
                           { strength:     Sequel.case(strengths, Sequel[:strength], Sequel[:id]),
                             last_decayed: serialize_timestamp(updates.values.first.fetch(:last_decayed)) }
                         end
                return if rows.where(id: updates.keys).update(values) == updates.size

                raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict, 'maintenance write not acknowledged'
              end

              def apply_maintenance!(changes:)
                expired = Set.new
                changes.each do |id, change|
                  if change == :prune
                    expired << id
                    @persisted_trace_rows.delete(id)
                    next
                  end

                  @traces[id] = @traces.fetch(id).merge(change)
                  next unless @local_db

                  row = @persisted_trace_rows.fetch(id)
                  if change.key?(:storage_tier)
                    row[:storage_tier] = change[:storage_tier].to_s
                  else
                    row[:strength] = change[:strength]
                    row[:last_decayed] = serialize_timestamp(change[:last_decayed])
                  end
                end
                remove_traces!(ids: expired) unless expired.empty?
                { updated: changes.size - expired.size, removed: expired.size }
              end
            end
          end
        end
      end
    end
  end
end
