# frozen_string_literal: true

require 'sequel'
require 'legion/data/local'
require 'legion/data/helper'
require 'legion/json'
require 'legion/extensions/agentic/memory/trace/helpers/trace'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          class << self
            include Legion::Data::Helper

            def local_database(**)
              return unless local_data_connected?

              database = local_data_connection
              return unless database

              # The owner registers migrations before connecting. If migrations
              # are disabled, a connected handle may still lack either model.
              require 'legion/extensions/agentic/memory/trace/models/trace'
              require 'legion/extensions/agentic/memory/trace/models/association'

              # Check both models on this handle, including after reconnect.
              # columns! uses LIMIT 0, so no private records are loaded.
              Legion::Data::Model::Local::Memory::Trace.on(database: database).select(:trace_id, :partition_id).columns!
              Legion::Data::Model::Local::Memory::Association.on(database: database).select(:trace_id_a, :partition_id).columns!
              database
            rescue Sequel::Error, IOError => e
              handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                               level: :warn, operation: :memory_local_readiness)
              nil
            end
          end

          module Helpers
            # A store is a view of a partition, not a catalog of its rows. Only
            # explicit deletes, dirty fields and link increments cross a flush.
            module LocalPersistence
              class WriteConflict < StandardError; end

              TIMESTAMPS = %i[created_at last_reinforced last_decayed].freeze

              def bound_to?(database:, **)
                @local_db.equal?(database)
              end

              def pending_changes?(**)
                @mutex.synchronize { @dirty_trace_ids.any? || @deleted_trace_ids.any? || @pending_links.any? }
              end

              def save_to_local(**)
                db = Legion::Extensions::Agentic::Memory::Trace.local_database
                # A missing handle is a normal no-op only for an unbound store.
                if @local_db && !@local_db.equal?(db)
                  raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict,
                        'local connection changed'
                end
                return false unless db

                @mutex.synchronize do
                  return true if @dirty_trace_ids.empty? && @deleted_trace_ids.empty? && @pending_links.empty?

                  policy = Legion::Extensions::Agentic::Memory.settings[:trace]
                  Legion::Extensions::Agentic::Memory::Validation.trace!(trace: policy)
                  rows = @scope.rows(db: db)
                  changes = {}
                  counts = {}
                  db.transaction(mode: :immediate) do
                    @dirty_trace_ids.each do |id|
                      changes[id] = persist_trace(rows: rows, id: id)
                    end
                    persist_deletes(db: db, rows: rows, batch_size: policy[:local_batch_size], changes: changes)
                    @pending_links.each do |pair, delta|
                      counts[pair] = persist_link(db: db, rows: rows, pair: pair, delta: delta, policy: policy)
                    end
                  end
                  acknowledge_changes(changes: changes, counts: counts, policy: policy)
                end
                true
              end

              def load_from_local(**)
                @local_db = Legion::Extensions::Agentic::Memory::Trace.local_database
                return unless @local_db
                return if @selection[:trace_ids] == []

                batch_size = Legion::Extensions::Agentic::Memory.settings[:trace][:local_batch_size]

                @mutex.synchronize do
                  rows = @scope.rows(db: @local_db)
                  rows = history_rows(rows: rows) unless @identity
                  @local_db.transaction do
                    selected_rows(rows: rows).each do |row|
                      trace = deserialize_trace_from_db(row)
                      next if Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.operational_trace?(trace: trace)

                      @traces[row[:trace_id]] = trace
                      # Use the exact on-disk text for compare-and-set. Older
                      # installations wrote timestamps without an offset.
                      TIMESTAMPS.each { |field| row[field] = row.delete(:"raw_#{field}") }
                      @persisted_trace_rows[row[:trace_id]] = row
                    end
                    restrict_links(rows: rows, batch_size: batch_size)
                    load_local_associations(db: @local_db, batch_size: batch_size) if @selection.empty? || @selection[:links]
                  end
                end
              end

              # Run only on a fresh private view inside the caller's write transaction.
              # Select IDs directly so erasure has no retrieval cap or payload load.
              def delete_owned_traces(**)
                raise ArgumentError, 'a private owner is required' unless @identity && @scope.valid?
                raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict, 'local storage unavailable' unless @local_db

                @mutex.synchronize do
                  @deleted_trace_ids.merge(@scope.rows(db: @local_db).select_map(:trace_id))
                  @delete_owner = true
                  @deleted_trace_ids.size
                end
              end

              private

              # Suppress historical log messages before ranking or limiting.
              # Quota still counts these protected rows in their original scope.
              def history_rows(rows:)
                rows.where(Sequel.lit(<<~SQL))
                  CASE WHEN trace_type = 'episodic' AND origin = 'direct_experience' AND unresolved = 1
                            AND json_valid(domain_tags) AND length(content) > 0 THEN
                    NOT (json_array_length(domain_tags) = 2 AND json_extract(domain_tags, '$[0]') = 'error'
                         AND CASE WHEN json_valid(content) THEN json_type(content) NOT IN ('array', 'object') ELSE 1 END
                         AND json_extract(domain_tags, '$[1]') = CASE
                           WHEN substr(content, 1, 1) = '[' AND instr(content, ']') > 2
                             THEN lower(substr(content, 2, instr(content, ']') - 2))
                           ELSE 'unknown' END)
                  ELSE 1 END
                SQL
              end

              def selected_rows(rows:)
                rows = rows.select_append(*TIMESTAMPS.map { |field| Sequel.cast(field, String).as(:"raw_#{field}") })
                if @selection[:public_decay]
                  raise ArgumentError, 'public decay requires a named public scope' if @identity || !@scope.valid?

                  # The existing last-decayed timestamp rotates eligible public
                  # rows across restarts without a second progress table.
                  return rows.where(unresolved: false).exclude(trace_type: 'firmware').exclude(base_decay_rate: 0)
                             .order(:last_decayed, :id).limit(@selection.fetch(:limit))
                end

                rows = rows.where(trace_id: @selection[:trace_ids]) if @selection[:trace_ids]
                rows = rows.where(trace_type: @selection[:type].to_s) if @selection[:type]
                if @selection[:domain_tag]
                  rows = rows.where(Sequel.lit('EXISTS (SELECT 1 FROM json_each(domain_tags) WHERE value = ?)', @selection[:domain_tag].to_s))
                end
                rows = rows.where(Sequel[:strength] >= @selection[:min_strength]) if @selection[:min_strength]
                return rows unless @selection[:limit]

                rows.order(Sequel.desc(:strength), Sequel.desc(:id)).limit(@selection[:limit])
              end

              # An older store may have linked owners. Do not expose even the
              # identifiers of those neighbors, including on a single-row read.
              def restrict_links(rows:, batch_size:)
                visible = @traces.keys.to_set
                if @selection.any?
                  referenced = @traces.values.flat_map do |trace|
                    [*trace[:associated_traces], *trace[:child_trace_ids], trace[:parent_trace_id]]
                  end
                  (referenced.compact.uniq - @traces.keys).each_slice(batch_size) do |ids|
                    visible.merge(rows.where(trace_id: ids).select_map(:trace_id))
                  end
                end
                @traces.each_value do |trace|
                  trace[:associated_traces].select! { |id| visible.include?(id) }
                  trace[:child_trace_ids].select! { |id| visible.include?(id) }
                  trace[:parent_trace_id] = nil unless visible.include?(trace[:parent_trace_id])
                end
              end

              def load_local_associations(db:, batch_size:)
                rows = Legion::Data::Model::Local::Memory::Association.on(database: db).where(partition_id: @partition_id)
                if @selection.empty?
                  rows.each { |row| load_association_row(row: row) }
                else
                  @traces.keys.each_slice(batch_size) do |ids|
                    rows.where(trace_id_a: ids).each { |row| load_association_row(row: row) }
                  end
                end
              end

              def load_association_row(row:)
                a = row[:trace_id_a]
                b = row[:trace_id_b]
                @associations[a][b] = row[:coactivation_count] if @traces.key?(a) && @traces.key?(b)
              end

              def persist_trace(rows:, id:)
                row = serialize_trace_for_db(@traces.fetch(id))
                unless row[:partition_id].to_s == @partition_id && @scope.permits?(tags: @traces[id][:domain_tags])
                  raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict, 'trace moved outside its scope'
                end

                prior = @persisted_trace_rows[id]
                unless prior
                  inserted_id = rows.insert(row)
                  if rows.where(trace_id: id).empty?
                    raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict,
                          'trace insert not acknowledged'
                  end

                  return row.merge(id: inserted_id)
                end

                # A stale writer must never recreate a deleted row or overwrite
                # an unrelated change. Links have their own additive writes below.
                changes = row.reject { |field, value| field == :associated_traces || prior[field] == value }
                return prior if changes.empty?

                target = rows.where(trace_id: id).where(prior.slice(*changes.keys))
                unless target.update(changes) == 1
                  raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict,
                        'trace changed since read'
                end

                prior.merge(changes)
              end

              def persist_deletes(db:, rows:, batch_size:, changes:, trace_ids: @deleted_trace_ids)
                return if trace_ids.empty?

                links = Legion::Data::Model::Local::Memory::Association.on(database: db).where(partition_id: @partition_id)
                trace_ids.each_slice(batch_size) do |batch|
                  ids = rows.where(trace_id: batch).select_map(:trace_id)
                  next if ids.empty?

                  # Direct quota calls stage deletions. An intervening writer
                  # can protect a trace before the caller flushes this store.
                  guarded = ids.select { |id| @quota_delete_ids.include?(id) }
                  if guarded.any? && Legion::Extensions::Agentic::Memory::Trace::Quota.evictable_rows(rows: rows.where(trace_id: guarded)).count != guarded.size
                    raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict, 'quota candidate became protected'
                  end

                  links.where(Sequel.|({ trace_id_a: ids }, { trace_id_b: ids })).delete
                  unless rows.where(trace_id: ids).delete == ids.size
                    raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict,
                          'trace deletion not acknowledged'
                  end

                  remove_deleted_references(rows: rows, ids: ids, changes: changes) unless @delete_owner
                end
              end

              def remove_deleted_references(rows:, ids:, changes:)
                %i[associated_traces child_ids].each do |field|
                  references = rows.where(Sequel.lit('EXISTS (SELECT 1 FROM json_each(?) WHERE value IN ?)', Sequel.identifier(field), ids))
                  references.select(:trace_id, field).each do |row|
                    value = Legion::JSON.dump(Legion::JSON.load(row[field]) - ids)
                    rows.where(trace_id: row[:trace_id]).update(field => value)
                    record_reference_change(changes: changes, row: row, field: field, value: value)
                  end
                end
                children = rows.where(parent_id: ids)
                children.select(:trace_id, :parent_id).each do |row|
                  record_reference_change(changes: changes, row: row, field: :parent_id, value: nil)
                end
                children.update(parent_id: nil)
              end

              # Advance the comparison value only for a link we actually read.
              # A different writer's link change must still conflict on save.
              def record_reference_change(changes:, row:, field:, value:)
                id = row[:trace_id]
                prior = changes[id] || @persisted_trace_rows[id]
                changes[id] = prior.merge(field => value) if prior && prior[field] == row[field]
              end

              def persist_link(db:, rows:, pair:, delta:, policy:)
                endpoints = rows.where(trace_id: pair).select_hash(:trace_id, :associated_traces)
                unless endpoints.size == 2
                  raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict,
                        'missing association endpoint'
                end

                links = Legion::Data::Model::Local::Memory::Association.on(database: db).where(partition_id: @partition_id)
                a, b = pair
                counts = [[a, b], [b, a]].map do |source, target|
                  key = { trace_id_a: source, trace_id_b: target }
                  current = links.where(key).get(:coactivation_count)
                  total = current.to_i + delta
                  if current.nil?
                    links.insert(key.merge(partition_id: @partition_id, coactivation_count: total))
                  else
                    links.where(key).update(coactivation_count: total)
                  end
                  if total >= policy[:coactivation_threshold]
                    add_neighbor(rows: rows, source: source, target: target, raw: endpoints[source], max: policy[:max_associations])
                  end
                  total
                end
                counts.first
              end

              def add_neighbor(rows:, source:, target:, raw:, max:)
                neighbors = raw ? Legion::JSON.load(raw) : []
                return if neighbors.include?(target) || neighbors.size >= max

                rows.where(trace_id: source).update(associated_traces: Legion::JSON.dump(neighbors + [target]))
              end

              def acknowledge_changes(changes:, counts:, policy:)
                @persisted_trace_rows.merge!(changes)
                @deleted_trace_ids.each { |id| @persisted_trace_rows.delete(id) }
                counts.each do |(a, b), count|
                  @associations[a][b] = @associations[b][a] = count
                  link_traces(id_a: a, id_b: b, max: policy[:max_associations]) if count >= policy[:coactivation_threshold]
                end
                @dirty_trace_ids.clear
                @deleted_trace_ids.clear
                @quota_delete_ids.clear
                @pending_links.clear
                @delete_owner = false
              end
            end
          end
        end
      end
    end
  end
end
