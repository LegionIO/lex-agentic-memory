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
                budget = scheduled ? batch_size : rows.count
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
                usage = @mutex.synchronize do
                  maintenance_database.transaction(mode: :deferred) do
                    local_usage(rows: rows, ceiling: quota.max_traces + 1, evicting: false)
                  end
                end
                { evicted: removed, within_limits: usage[:count] <= quota.max_traces && usage[:bytes] <= quota.max_bytes }
              end

              # Direct Quota callers retain their normal explicit flush boundary.
              def stage_quota!(quota:, limit: nil, **)
                raise ArgumentError, 'quota requires a complete store view' unless @selection.empty?

                enforce_memory_limit!(quota: quota, limit: limit)[:evicted]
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
                  traces = quota_traces
                  sizes = traces.to_h { |trace| [trace[:trace_id], content_bytes(trace)] }
                  bytes = sizes.values.sum
                  # A direct caller can trim its own uncommitted inserts before
                  # flushing. Preserve edits to rows already in the database.
                  protected_ids = @local_db ? pending_trace_ids.keep_if { |id| @persisted_trace_rows.key?(id) } : Set.new
                  ids = quota.eviction_ids(count: traces.size, bytes: bytes, limit: limit || traces.size) do |limit:, positive_only:, skip:|
                    excluded = protected_ids | skip
                    candidates = traces.reject { |row| excluded.include?(row[:trace_id]) || (positive_only && sizes.fetch(row[:trace_id]).zero?) }
                    ranked = Legion::Extensions::Agentic::Memory::Trace::Quota.candidates(traces: candidates, count: limit, eviction: quota.eviction)
                    ranked.map { |trace| [trace[:trace_id], sizes.fetch(trace[:trace_id])] }
                  end
                  stage_evictions(ids: ids)
                  remaining = bytes - ids.sum { |id| sizes.fetch(id) }
                  { evicted: ids.size, within_limits: traces.size - ids.size <= quota.max_traces && remaining <= quota.max_bytes }
                end
              end

              def evict_local_batch!(rows:, quota:, limit:)
                @mutex.synchronize do
                  db = maintenance_database
                  references = {}
                  ids = db.transaction(mode: :immediate) do
                    # Recheck scope, payload sizes and ranking in one reservation.
                    usage = local_usage(rows: rows, ceiling: quota.max_traces + limit, evicting: true)
                    batch = quota.eviction_ids(**usage, limit: limit) do |**selection|
                      local_quota_candidates(rows: rows, eviction: quota.eviction, **selection)
                    end
                    persist_deletes(db: db, rows: rows, trace_ids: batch, batch_size: limit, changes: references)
                    batch
                  end
                  @persisted_trace_rows.merge!(references)
                  ids.each { |id| @persisted_trace_rows.delete(id) }
                  remove_traces!(ids: ids.to_set) unless ids.empty?
                  ids.size
                end
              end

              # Reaching the ceiling already fills the batch by count alone.
              # Below it, the same aggregate covers the entire authorized view.
              def local_usage(rows:, ceiling:, evicting:)
                rows = rows.exclude(trace_id: @deleted_trace_ids.to_a) if evicting && @deleted_trace_ids.any?
                sample = rows.select(stored_bytes.as(:payload_bytes)).limit(ceiling).from_self
                summary = sample.select(Sequel.function(:count, 1).as(:n), Sequel.function(:sum, :payload_bytes).as(:bytes)).first
                usage = { count: summary[:n], bytes: summary[:bytes].to_i }
                return usage if @dirty_trace_ids.empty? || usage[:count] >= ceiling

                # A staged shrink must not cause an extra deletion. A staged
                # increase counts toward the report only until it is committed.
                current = rows.where(trace_id: @dirty_trace_ids.to_a).select_map([:trace_id, stored_bytes.as(:payload_bytes)]).to_h
                @dirty_trace_ids.each do |id|
                  delta = content_bytes(@traces.fetch(id)) - current.fetch(id, 0)
                  usage[:count] += 1 unless evicting || current.key?(id)
                  usage[:bytes] += evicting ? [delta, 0].min : [delta, 0].max
                end
                usage
              end

              def stored_bytes
                Sequel.function(:length, Sequel.cast(:content, :blob))
              end

              def pending_trace_ids
                protected_ids = @dirty_trace_ids | @deleted_trace_ids
                @pending_links.each_key { |pair| protected_ids.merge(pair) }
                protected_ids
              end

              def local_quota_candidates(rows:, eviction:, limit:, positive_only:, skip:)
                protected_ids = pending_trace_ids | skip
                eligible = Legion::Extensions::Agentic::Memory::Trace::Quota.evictable_rows(rows: rows)
                eligible = eligible.exclude(trace_id: protected_ids.to_a) unless protected_ids.empty?
                eligible = eligible.where(stored_bytes >= 1) if positive_only
                order = eviction == :lru ? reinforcement_order(db: rows.db) : [Sequel.function(:coalesce, :confidence, 0.0)]
                eligible.order(*order, :trace_id).limit(limit).select_map([:trace_id, stored_bytes.as(:payload_bytes)])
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
                rows = rows.where(unresolved: false).exclude(trace_type: 'firmware') if @selection[:public_decay]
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
