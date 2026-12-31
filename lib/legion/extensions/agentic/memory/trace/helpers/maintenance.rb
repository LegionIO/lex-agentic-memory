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
            # Each slice computes from a snapshot and reserves only the SQLite writer.
            module Maintenance
              # The timer drains one batch. An explicit call can finish the
              # original backlog but cannot chase concurrent inserts forever.
              def enforce_trace_limit!(quota:, batch_size:, scheduled:, **)
                quota_view = scheduled && @local_db && @selection[:quota_only] && !@identity
                raise ArgumentError, 'quota requires a complete store view' unless @selection.empty? || quota_view
                return enforce_memory_limit!(quota: quota, limit: scheduled ? batch_size : nil) unless @local_db

                rows = @scope.rows(db: maintenance_database)
                budget = scheduled ? batch_size : rows.count
                removed = 0
                while budget.positive?
                  break if Legion::Settings[:client][:shutting_down]

                  limit = [budget, batch_size].min
                  budget -= limit
                  count = evict_local_batch!(rows: rows, quota: quota, limit: limit, scheduled: scheduled)
                  return { deferred: true, reason: count, evicted: removed } if count.is_a?(Symbol)

                  removed += count
                  break if count < limit

                  Thread.pass if budget.positive?
                end
                db = maintenance_database
                usage = db.transaction(mode: :deferred) do
                  local_usage(rows: rows, view: @view.get, ceiling: quota.max_traces + 1, evicting: false)
                end
                { evicted: removed, within_limits: usage[:count] <= quota.max_traces && usage[:bytes] <= quota.max_bytes }
              end

              # Direct Quota callers retain their normal explicit flush boundary.
              def stage_quota!(quota:, limit: nil, **)
                raise ArgumentError, 'quota requires a complete store view' unless @selection.empty?

                enforce_memory_limit!(quota: quota, limit: limit)[:evicted]
              end

              def maintain_batch(traces:, page_writes: nil, **)
                view = @view.get
                protected_ids = pending_trace_ids(view: view)
                changes = {}
                traces.each do |trace|
                  id = trace.fetch(:trace_id)
                  next unless trace.is_a?(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store::Record)
                  next unless view.traces[id]&.version.equal?(trace.version)
                  next if protected_ids.include?(id)

                  change = yield view.traces.fetch(id: id)
                  changes[id] = change if change
                end
                return { updated: 0, removed: 0 } if changes.empty?

                references = {}
                if @local_db
                  db = maintenance_database
                  if page_writes
                    return page_writes << lambda do
                      persist_maintenance!(db: db, view: view, changes: changes, references: references)
                      db.after_commit { publish_committed_maintenance!(expected: changes) }
                      removed = changes.count { |_, change| change == :prune }
                      { updated: changes.size - removed, removed: removed }
                    end
                  end

                  committed = db.transaction(mode: :immediate) do
                    persist_maintenance!(db: db, view: view, changes: changes, references: references)
                    true
                  end
                  return { updated: 0, removed: 0 } unless committed
                end

                apply_maintenance!(view: view, changes: changes, references: references)
              end

              private

              def enforce_memory_limit!(quota:, limit:)
                view = @view.get
                traces = quota_traces(view: view)
                sizes = traces.to_h { |trace| [trace[:trace_id], content_bytes(trace, view: view)] }
                bytes = sizes.values.sum
                # Direct callers can trim uncommitted inserts before flushing,
                # while submitted writes and edits to existing rows are protected.
                protected_ids = pending_trace_ids(view: view).keep_if { |id| view.rows.key?(id: id) || view.submitted&.dirty&.include?(id) }
                ids = quota.eviction_ids(count: traces.size, bytes: bytes, limit: limit || traces.size) do |limit:, positive_only:, skip:|
                  excluded = protected_ids | skip
                  candidates = traces.reject { |row| excluded.include?(row[:trace_id]) || (positive_only && sizes.fetch(row[:trace_id]).zero?) }
                  ranked = Legion::Extensions::Agentic::Memory::Trace::Quota.candidates(traces: candidates, count: limit, eviction: quota.eviction)
                  ranked.map { |trace| [trace[:trace_id], sizes.fetch(trace[:trace_id])] }
                end
                removed = stage_evictions(view: view, ids: ids)
                remaining = bytes - removed.sum { |id| sizes.fetch(id) }
                { evicted: removed.size, within_limits: traces.size - removed.size <= quota.max_traces && remaining <= quota.max_bytes }
              end

              # Rank on a read snapshot. In WAL mode a foreground writer can
              # commit during this query. Never delete from a stale ranking.
              def evict_local_batch!(rows:, quota:, limit:, scheduled:)
                db = maintenance_database
                page_size = quota_ranking_page_size(scheduled: scheduled, eviction: quota.eviction)
                references = {}
                view = nil
                changes = db.transaction(mode: scheduled ? :deferred : :immediate) do
                  publish_committed_maintenance! unless scheduled
                  view = @view.get
                  next :writer_busy if view.committing || view.submitted

                  usage = local_usage(rows: rows, view: view, ceiling: quota.max_traces + limit, evicting: true)
                  batch = quota.eviction_ids(**usage, limit: limit) do |**selection|
                    local_quota_candidates(rows: rows, view: view, eviction: quota.eviction, page_size: page_size, **selection)
                  end
                  next :shutting_down if scheduled && Legion::Settings[:client][:shutting_down]

                  persist_deletes(db: db, rows: rows, trace_ids: batch, batch_size: limit, changes: references, view: view, ranked: true)
                  # A concurrent staged shrink can change both the overage and ranking.
                  raise Sequel::Rollback unless @view.get.equal?(view)

                  planned = batch.to_h { |id| [id, :prune] }
                  stage_maintenance(db: db, current: view, view: view, changes: planned, references: references)
                  planned
                end
                return changes if changes.is_a?(Symbol)
                return 0 unless changes&.any?

                apply_maintenance!(view: view, changes: changes, references: references)[:removed]
              rescue Sequel::DatabaseError => e
                raise unless scheduled && e.wrapped_exception.is_a?(::SQLite3::BusyException)

                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_quota_deferred, error_class: e.class.name, scheduled: scheduled, reason: :writer_busy)
                :writer_busy
              end

              def quota_ranking_page_size(scheduled:, eviction:)
                return unless scheduled && eviction == :lru

                size = Legion::Extensions::Agentic::Memory.settings[:quota][:ranking_page_size]
                Legion::Extensions::Agentic::Memory::Validation.integer!(value: size, name: 'quota.ranking_page_size', range: 1..10_000)
                size
              end

              # Reaching the ceiling already fills the batch by count alone.
              # Below it, the same aggregate covers the entire authorized view.
              def local_usage(rows:, view:, ceiling:, evicting:)
                rows = rows.exclude(trace_id: view.deleted.to_a) if evicting && view.deleted.any?
                sample = rows.select(stored_bytes.as(:payload_bytes)).limit(ceiling).from_self
                summary = sample.select(Sequel.function(:count, 1).as(:n), Sequel.function(:sum, :payload_bytes).as(:bytes)).first
                usage = { count: summary[:n], bytes: summary[:bytes].to_i }
                return usage if view.dirty.empty? || usage[:count] >= ceiling

                # A staged shrink must not cause an extra deletion. A staged
                # increase counts toward the report only until it is committed.
                current = rows.where(trace_id: view.dirty.to_a).select_map([:trace_id, stored_bytes.as(:payload_bytes)]).to_h
                view.dirty.each do |id|
                  delta = content_bytes(view.traces.fetch(id: id), view: view) - current.fetch(id, 0)
                  usage[:count] += 1 unless evicting || current.key?(id)
                  usage[:bytes] += evicting ? [delta, 0].min : [delta, 0].max
                end
                usage
              end

              def stored_bytes
                Sequel.function(:length, Sequel.cast(:content, :blob))
              end

              def pending_trace_ids(view:)
                protected_ids = view.dirty | view.deleted
                protected_ids.merge(view.committing[:changes].keys) if view.committing
                view.links.each_key { |pair| protected_ids.merge(pair) }
                protected_ids
              end

              def local_quota_candidates(rows:, view:, eviction:, limit:, positive_only:, skip:, page_size:)
                protected_ids = pending_trace_ids(view: view) | skip
                eligible = Legion::Extensions::Agentic::Memory::Trace::Quota.evictable_rows(rows: rows)
                eligible = eligible.exclude(trace_id: protected_ids.to_a) unless protected_ids.empty?
                eligible = eligible.where(stored_bytes >= 1) if positive_only
                order = eviction == :lru ? timestamp_order(db: rows.db, field: :last_reinforced) : [Sequel.function(:coalesce, :confidence, 0.0)]
                eligible = rank_lru_pages(rows: eligible, order: order, limit: limit, size: page_size) if page_size
                eligible.order(*order, :trace_id).limit(limit).select_map([:trace_id, stored_bytes.as(:payload_bytes)])
              end

              # A row outside the oldest N already seen cannot enter the
              # final N. Rank each page with only those previous winners in
              # the same read snapshot, yielding between SQLite sorts.
              def rank_lru_pages(rows:, order:, limit:, size:)
                # Seek occupied ranges using physical IDs only. The scoped
                # relation still applies every ownership and eviction filter.
                partition = Legion::Data::Model::Local::Memory::Trace.on(database: rows.db).where(partition_id: @partition_id)
                first = partition.order(:id).get(:id)
                last = partition.order(Sequel.desc(:id)).get(:id)
                return rows unless first && last - first >= size

                candidates = rows.select(:id, :last_reinforced, :trace_id)
                winners = []
                while first && first <= last
                  return rows.where(id: []) if Legion::Settings[:client][:shutting_down]

                  stop = [first + size - 1, last].min
                  page = candidates.where(id: first..stop)
                  page = page.union(candidates.where(id: winners), all: true) if winners.any?
                  winners = page.order(*order, :trace_id).limit(limit).select_map(:id)
                  break if stop == last

                  Thread.pass
                  first = partition.where(Sequel[:id] > stop).order(:id).get(:id)
                end
                rows.where(id: winners)
              end

              # Legacy SQLite rows use local wall time, newer rows carry an
              # offset. Compare whole seconds and fractions separately because
              # SQLite's date functions round away sub-millisecond differences.
              def timestamp_order(db:, field:)
                stamp = Sequel.function(:coalesce, field, Time.at(0).utc.iso8601(6))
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
                db = @local_db
                unless db && Legion::Extensions::Agentic::Memory::Trace.current_binding?(store: self) && !db.in_transaction?
                  raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict,
                        'maintenance requires the original idle connection'
                end

                db
              end

              def persist_maintenance!(db:, view:, changes:, references:)
                rows = @scope.rows(db: db)
                publish_committed_maintenance!
                # Recheck both the durable rows and the in-process versions.
                filter_stale!(rows: rows, changes: changes, view: view)
                current = @view.get
                protected_ids = pending_trace_ids(view: current)
                changes.keep_if { |id, _| !protected_ids.include?(id) && current.traces[id].equal?(view.traces[id]) }
                expired = changes.select { |_, change| change == :prune }.keys
                persist_deletes(db: db, rows: rows, trace_ids: expired, batch_size: changes.size, changes: references, view: view) unless expired.empty?
                updates = changes.except(*expired)
                write_maintenance!(rows: rows, updates: updates, view: view) unless updates.empty?
                latest = @view.get
                unless latest.equal?(current)
                  pending = pending_trace_ids(view: latest)
                  raise Sequel::Rollback if changes.any? { |id, _| !latest.traces[id].equal?(current.traces[id]) || pending.include?(id) }
                end

                stage_maintenance(db: db, current: latest, view: view, changes: changes, references: references)
              end

              # Publish only after COMMIT. If the next writer reaches SQLite
              # before the maintenance caller resumes, it can finish publishing
              # this exact batch first. A rollback leaves the old view intact.
              def stage_maintenance(db:, current:, view:, changes:, references:)
                return if changes.empty?

                batch = { view: view, changes: changes.freeze, references: references.freeze }.freeze
                db.after_rollback do
                  @view.update { |live| live.committing.equal?(batch) ? live.with(committing: nil) : live }
                end
                raise Sequel::Rollback unless @view.compare_and_set(current, current.with(committing: batch))
              end

              # Invoked by the original writer after commit, or by another
              # writer after it has obtained the next SQLite write transaction.
              def publish_committed_maintenance!(expected: nil)
                return unless @view.get.committing

                @view.update do |current|
                  batch = current.committing
                  next current unless batch && (expected.nil? || expected.equal?(batch[:changes]))

                  maintenance_view(current: current, **batch).first
                end
              end

              def filter_stale!(rows:, changes:, view:)
                rows = rows.where(unresolved: false).exclude(trace_type: 'firmware') if @selection[:public_decay]
                fields = %i[strength peak_strength emotional_intensity base_decay_rate reinforcement_count storage_tier unresolved trace_type]
                valid = {}
                # SQLite can resolve the partition and row IDs together. An
                # IN list of external trace IDs may scan the whole partition.
                ids = changes.keys.map { |id| view.rows.fetch(id: id).fetch(:id) }
                rows.where(id: ids).select(
                  :id, :trace_id, *fields, Sequel.cast(:last_reinforced, String).as(:reinforced),
                  Sequel.cast(:last_decayed, String).as(:decayed), Sequel.cast(:created_at, String).as(:created)
                ).each do |row|
                  id = row[:trace_id]
                  prior = view.rows[id]
                  next unless prior && prior[:id] == row[:id] && fields.all? { |field| prior[field] == row[field] }
                  next unless prior[:last_reinforced] == row[:reinforced] && prior[:last_decayed] == row[:decayed] && prior[:created_at] == row[:created]

                  valid[id] = true
                end
                changes.keep_if { |id, _| valid.key?(id) }
              end

              def write_maintenance!(rows:, updates:, view:)
                # A sweep changes either tiers or decay fields, never payloads.
                updates = updates.transform_keys { |id| view.rows.fetch(id: id).fetch(:id) }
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

              def apply_maintenance!(view:, changes:, references:)
                return { updated: 0, removed: 0 } if changes.empty?

                if @local_db
                  publish_committed_maintenance!(expected: changes)
                  removed = changes.count { |_, change| change == :prune }
                  return { updated: changes.size - removed, removed: removed }
                end

                result = nil
                @view.update do |current|
                  revised, result = maintenance_view(current: current, view: view, changes: changes, references: references)
                  revised
                end
                result
              end

              def maintenance_view(current:, view:, changes:, references:)
                traces = current.traces.dup
                rows = current.rows.dup
                references.each do |id, row|
                  rows[id] = row.freeze if current.rows[id].equal?(view.rows[id])
                end
                expired = Set.new
                updated = 0
                changes.each do |id, change|
                  next if !@local_db && !current.traces[id].equal?(view.traces[id])

                  if change == :prune
                    expired << id
                    rows.remove!(id: id)
                    next
                  end

                  if @local_db
                    next unless rows[id] && rows[id][:id] == view.rows[id][:id]

                    rows[id] = committed_maintenance(row: rows[id], prior: view.rows[id], change: change)
                  end
                  merge_maintenance(traces: traces, id: id, prior: view.traces[id], change: change)
                  updated += 1
                end

                result = { updated: updated, removed: expired.size }
                revised = current.with(traces: traces, rows: rows, committing: nil)
                revised = without_traces(view: revised, ids: expired) unless expired.empty?
                [revised, result]
              end

              # Always advance the committed comparison fields, even when a
              # foreground edit arrived just after COMMIT. Preserve later flushes.
              def committed_maintenance(row:, prior:, change:)
                values = if change.key?(:storage_tier)
                           { storage_tier: change[:storage_tier].to_s }
                         else
                           { strength: change[:strength], last_decayed: serialize_timestamp(change[:last_decayed]) }
                         end
                values.keep_if { |key, _| row[key] == prior[key] } unless row.equal?(prior)
                row.merge(values).freeze
              end

              def merge_maintenance(traces:, id:, prior:, change:)
                live = traces[id]
                return unless live

                unless live.equal?(prior)
                  change = change.select { |field, _| live[field] == prior[field] }
                  change = change.except(:strength, :storage_tier) if live[:last_reinforced] != prior[:last_reinforced]
                  return if change.empty?
                end

                traces[id] = live.revised(fields: change)
              end
            end
          end
        end
      end
    end
  end
end
