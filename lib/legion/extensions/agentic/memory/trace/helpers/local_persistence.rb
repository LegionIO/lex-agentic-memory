# frozen_string_literal: true

require 'sequel'
require 'legion/data/local'
require 'legion/data/helper'
require 'legion/json'
require 'legion/extensions/agentic/memory/trace/helpers/trace'
require 'legion/extensions/agentic/memory/trace/helpers/trace_receipt'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          class << self
            include Legion::Data::Helper

            def current_binding?(store:, **)
              return true unless store.is_a?(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store)
              return true if store.bound_to?(database: nil)

              local_data_connected? && store.bound_to?(database: local_data_connection)
            end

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
              class StaleWindow < WriteConflict; end

              TIMESTAMPS = %i[created_at last_reinforced last_decayed].freeze

              def bound_to?(database:, **)
                @local_db.equal?(database)
              end

              def pending_changes?(**) = @view.get.pending?

              def save_to_local(source_ids: [], before_trace_id: nil, **)
                return false unless @local_db

                db = @local_db
                ensure_binding!
                return true unless pending_changes? || @selection[:dream]

                policy = Legion::Extensions::Agentic::Memory.settings[:trace]
                Legion::Extensions::Agentic::Memory::Validation.trace!(trace: policy)
                rows = @scope.rows(db: db)
                saved = db.transaction(mode: :immediate, savepoint: true) do
                  publish_committed_maintenance!
                  advance_dream_page!(db: db, rows: rows, source_ids: source_ids, before_trace_id: before_trace_id) if @selection[:dream]
                  # Capture after SQLite admits the writer. No SQL or user
                  # callbacks run inside the atomic publication.
                  snapshot = @view.update do |current|
                    next current unless current.pending?
                    raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict, 'flush awaiting commit' if current.submitted

                    current.with(submitted: current)
                  end.submitted
                  next true unless snapshot

                  db.after_rollback(savepoint: true) do
                    @view.update { |view| view.submitted.equal?(snapshot) ? view.with(submitted: nil) : view }
                  end
                  changes = {}
                  counts = {}
                  snapshot.dirty.each do |id|
                    changes[id] = persist_trace(rows: rows, id: id, view: snapshot)
                  end
                  persist_deletes(db: db, rows: rows, batch_size: policy[:local_batch_size], changes: changes,
                                  view: snapshot, trace_ids: snapshot.deleted)
                  snapshot.links.each do |pair, delta|
                    counts[pair] = persist_link(db: db, rows: rows, pair: pair, delta: delta, policy: policy,
                                                expected: pair.map { |id| (changes[id] || snapshot.rows.fetch(id: id)).fetch(:id) })
                  end
                  db.after_commit(savepoint: true) do
                    acknowledge_changes(snapshot: snapshot, changes: changes, counts: counts, policy: policy)
                    committed_view_recipient&.publish_dream!(snapshot: snapshot, changes: changes, counts: counts, policy: policy)
                  end
                  true
                end
                return true if saved

                raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict, 'local write rolled back'
              end

              def load_from_local(**)
                return unless @local_db
                return if @selection[:trace_ids] == []

                ensure_binding!

                current = @view.get
                raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict, 'cannot replace pending edits' if current.pending?

                batch_size = Legion::Extensions::Agentic::Memory.settings[:trace][:local_batch_size]
                traces = {}
                associations = {}
                persisted = {}
                rows = @scope.rows(db: @local_db)
                rows = history_rows(rows: rows) unless @identity
                @local_db.transaction do
                  load_selected_rows(rows: rows, traces: traces, persisted: persisted)
                  restrict_links(rows: rows, batch_size: batch_size, traces: traces) unless @selection[:maintenance_ids]
                  if @selection.empty? || @selection[:links]
                    load_local_associations(db: @local_db, batch_size: batch_size, traces: traces, associations: associations)
                  end
                end
                traces.transform_values! { |trace| Legion::Extensions::Agentic::Memory::Trace::Helpers::Store::Record.new(fields: trace) }
                associations.each_value(&:freeze)
                loaded = current.with(
                  traces:       Legion::Extensions::Agentic::Memory::Trace::Helpers::Store::Index.new(entries: traces, page_size: @page_size),
                  rows:         Legion::Extensions::Agentic::Memory::Trace::Helpers::Store::Index.new(entries: persisted, page_size: @page_size),
                  associations: associations
                )
                return true if @view.compare_and_set(current, loaded)

                raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict, 'store changed during load'
              end

              # Compaction resolves the existing local reader only at terminal
              # commit. Dream windows retain their explicitly selected reader.
              def committed_view_recipient
                recipient = @selection[:shared]
                return recipient unless recipient == true

                recipient = Legion::Extensions::Agentic::Memory::Trace.cached_store
                return unless recipient.is_a?(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store)
                return if recipient.equal?(self) || recipient.identity != identity || recipient.partition_id != partition_id
                return unless recipient.bound_to?(database: @local_db)

                recipient
              end
              private :committed_view_recipient

              # Run only on a fresh private view inside the caller's write transaction.
              # Select IDs directly so erasure has no retrieval cap or payload load.
              def delete_owned_traces(**)
                raise ArgumentError, 'a private owner is required' unless @identity && @scope.valid?
                raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict, 'local storage unavailable' unless @local_db

                view = @view.get
                ids = @scope.rows(db: @local_db).select_map(:trace_id).to_set
                erased = without_traces(view: view, ids: ids, stage: false).with(deleted: ids, delete_owner: true)
                return ids.size if @view.compare_and_set(view, erased)

                raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict, 'store changed during erasure'
              end

              private

              def ensure_binding!
                return ensure_current_window! if @selection[:dream]
                return if Legion::Extensions::Agentic::Memory::Trace.current_binding?(store: self)

                raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict, 'local connection changed'
              end

              def load_selected_rows(rows:, traces:, persisted:)
                read = lambda do |row|
                  trace = deserialize_trace_from_db(row)
                  next if Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.operational_trace?(trace: trace)

                  traces[row[:trace_id]] = trace
                  # Use the exact on-disk text for compare-and-set. Older
                  # installations wrote timestamps without an offset.
                  TIMESTAMPS.each { |field| row[field] = row.delete(:"raw_#{field}") }
                  persisted[row[:trace_id]] = row.freeze
                end
                return selected_rows(rows: rows).each(&read) unless @selection[:dream]

                inputs = dream_inputs(rows: rows)
                selected_rows(rows: dream_rows(rows: inputs)).each(&read)
                load_dream_links(rows: inputs, traces: traces, &read)
              end

              # Suppress historical log messages before ranking or limiting.
              # Quota still counts these protected rows in their original scope.
              def history_rows(rows:)
                rows.where(Sequel.lit(<<~SQL))
                  CASE WHEN trace_type = 'episodic' AND origin = 'direct_experience'
                            AND json_valid(domain_tags) AND length(content) > 0 THEN
                    NOT (json_array_length(domain_tags) = 2 AND json_extract(domain_tags, '$[0]') = 'error'
                         AND CASE WHEN json_valid(content) THEN json_type(content) NOT IN ('array', 'object') ELSE 1 END
                         AND ((unresolved = 1 AND json_extract(domain_tags, '$[1]') = CASE
                                WHEN substr(content, 1, 1) = '[' AND instr(content, ']') > 2
                                  THEN lower(substr(content, 2, instr(content, ']') - 2))
                                ELSE 'unknown' END)
                              OR (json_extract(domain_tags, '$[1]') = 'unknown' AND content GLOB '[A-Z]*:*'
                                  AND substr(content,1,instr(content,':') - 1) NOT GLOB '*[^A-Za-z0-9_]*'
                                  AND instr(content, char(10)) > 0 AND content GLOB '*.rb:[0-9]*:in *')))
                  ELSE 1 END
                SQL
              end

              def selected_rows(rows:)
                if @selection[:maintenance_ids]
                  # Only the fields used for eligibility, computation and conflict checks.
                  rows = rows.where(id: @selection[:maintenance_ids], unresolved: false).exclude(trace_type: 'firmware')
                             .select(:id, :trace_id, :partition_id, :trace_type, :unresolved, :strength, :peak_strength,
                                     :base_decay_rate, :emotional_intensity, :reinforcement_count, :storage_tier, *TIMESTAMPS)
                end
                rows = rows.select_append(*TIMESTAMPS.map { |field| Sequel.cast(field, String).as(:"raw_#{field}") })
                if @selection[:public_decay]
                  raise ArgumentError, 'public decay requires a named public scope' if @identity || !@scope.valid?

                  return rows.exclude(base_decay_rate: 0) if @selection[:maintenance_ids]

                  return rows.where(unresolved: false).exclude(trace_type: 'firmware').exclude(base_decay_rate: 0)
                             .order(:last_decayed, :id).limit(@selection.fetch(:limit))
                end

                rows = rows.where(trace_id: @selection[:trace_ids]) if @selection[:trace_ids]
                rows = rows.where(trace_type: @selection[:type].to_s) if @selection[:type]
                if @selection[:contact]
                  rows = contact_selection(rows: rows, contact: @selection[:contact])
                elsif @selection[:domain_tag]
                  rows = rows.where(Sequel.lit('EXISTS (SELECT 1 FROM json_each(domain_tags) WHERE value = ?)', @selection[:domain_tag].to_s))
                end
                rows = rows.where(Sequel[:strength] >= @selection[:min_strength]) if @selection[:min_strength]
                return rows unless @selection[:limit]

                rows.order(Sequel.desc(:strength), Sequel.desc(:id)).limit(@selection[:limit])
              end

              # Receipt-backed interactions have indexed IDs. Older interactions
              # used random IDs, so match their original events before limiting.
              def contact_selection(rows:, contact:)
                receipt = Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceReceipt
                events = contact.fetch(:events).uniq
                ids = events.map { |event| receipt.trace_id_for(kind: 'partner_interaction', scope: @scope, payload: contact, event_id: event) }
                query = contact.slice(:context_key, :generation).merge(events: events, limit: events.size)
                matches = @scope.contact_samples(rows: rows.where(trace_id: ids), **query)
                matches = @scope.contact_samples(rows: rows, **query) unless matches.size == events.size
                rows.where(id: matches.map { |row| row[:id] })
              end

              # An older store may have linked owners. Do not expose even the
              # identifiers of those neighbors, including on a single-row read.
              def restrict_links(rows:, batch_size:, traces:)
                visible = traces.keys.to_set
                if @selection.any?
                  referenced = traces.values.flat_map do |trace|
                    [*trace[:associated_traces], *trace[:child_trace_ids], trace[:parent_trace_id]]
                  end
                  (referenced.compact.uniq - traces.keys).each_slice(batch_size) do |ids|
                    visible.merge(rows.where(trace_id: ids).select_map(:trace_id))
                  end
                end
                traces.each_value do |trace|
                  trace[:associated_traces].select! { |id| visible.include?(id) }
                  trace[:child_trace_ids].select! { |id| visible.include?(id) }
                  trace[:parent_trace_id] = nil unless visible.include?(trace[:parent_trace_id])
                end
              end

              def load_local_associations(db:, batch_size:, traces:, associations:)
                rows = Legion::Data::Model::Local::Memory::Association.on(database: db).where(partition_id: @partition_id)
                rows = rows.where(trace_id_b: traces.keys) if @selection[:dream]
                if @selection.empty?
                  rows.each { |row| load_association_row(row: row, traces: traces, associations: associations) }
                else
                  traces.keys.each_slice(batch_size) do |ids|
                    rows.where(trace_id_a: ids).each { |row| load_association_row(row: row, traces: traces, associations: associations) }
                  end
                end
              end

              def load_association_row(row:, traces:, associations:)
                a = row[:trace_id_a]
                b = row[:trace_id_b]
                return unless traces.key?(a) && traces.key?(b)

                (associations[a] ||= {})[b] = row[:coactivation_count]
              end

              def persist_trace(rows:, id:, view:)
                row = serialize_trace_for_db(view.traces.fetch(id: id))
                unless row[:partition_id].to_s == @partition_id && @scope.permits?(tags: view.traces[id][:domain_tags])
                  raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict, 'trace moved outside its scope'
                end

                prior = view.rows[id]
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
                target = rows.where(trace_id: id, id: prior.fetch(:id)).where(prior.slice(*changes.keys))
                # Compare against the original bytes even if reinforcement
                # would merely reformat the values read from an older row.
                preserve_reinforced_evidence!(changes: changes, prior: prior, trace: view.traces[id]) if changes.key?(:reinforcement_count)
                if changes.empty?
                  return prior unless target.empty?

                  raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict, 'trace disappeared since read'
                end
                unless target.update(changes) == 1
                  raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict,
                        'trace changed since read'
                end

                prior.merge(changes)
              end

              def preserve_reinforced_evidence!(changes:, prior:, trace:)
                if changes.key?(:content)
                  payload = trace[:content_payload]
                  return unless payload.is_a?(Hash) || payload.is_a?(Array)

                  original = parse_db_content(prior[:content])
                  return unless payload.eql?(original) && Legion::JSON.dump(original) == changes[:content]
                end
                if changes.key?(:domain_tags)
                  tags = parse_db_json(prior[:domain_tags], 'domain_tags') { [] }
                  return unless tags.eql?(trace[:domain_tags])
                end

                changes.delete(:content)
                changes.delete(:domain_tags)
              end

              def persist_deletes(db:, rows:, batch_size:, changes:, trace_ids:, view:, ranked: false)
                return if trace_ids.empty?

                links = Legion::Data::Model::Local::Memory::Association.on(database: db).where(partition_id: @partition_id)
                trace_ids.each_slice(batch_size) do |batch|
                  # Look up physical IDs using the unique trace index. The
                  # scoped relation still authorizes every selected row.
                  physical_ids = Legion::Data::Model::Local::Memory::Trace.on(database: db).where(trace_id: batch).select(:id)
                  visible = rows.where(id: physical_ids).select_hash(:trace_id, :id)
                  unless ranked || view.delete_owner
                    visible.each do |id, physical|
                      next if view.rows[id]&.fetch(:id) == physical

                      raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict, 'delete target changed since read'
                    end
                  end
                  ids = visible.keys
                  next if ids.empty?

                  # Direct quota calls stage deletions. An intervening writer
                  # can protect a trace before the caller flushes this store.
                  guarded = ids.select { |id| view.evictions.include?(id) }
                  if guarded.any? && Legion::Extensions::Agentic::Memory::Trace::Quota.evictable_rows(rows: rows.where(trace_id: guarded)).count != guarded.size
                    raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict, 'quota candidate became protected'
                  end

                  links.where(Sequel.|({ trace_id_a: ids }, { trace_id_b: ids })).delete
                  unless rows.where(id: visible.values).delete == ids.size
                    raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict,
                          'trace deletion not acknowledged'
                  end

                  remove_deleted_references(rows: rows, ids: ids, changes: changes, view: view) unless view.delete_owner
                end
              end

              def remove_deleted_references(rows:, ids:, changes:, view:)
                # Match the partial index in the local memory migration. No
                # reference can be present in a row containing only empty lists.
                rows = rows.where(Sequel.lit("associated_traces != '[]' OR child_ids != '[]' OR parent_id IS NOT NULL"))
                %i[associated_traces child_ids].each do |field|
                  references = rows.where(Sequel.lit('EXISTS (SELECT 1 FROM json_each(?) WHERE value IN ?)', Sequel.identifier(field), ids))
                  references.select(:trace_id, field).each do |row|
                    value = Legion::JSON.dump(Legion::JSON.load(row[field]) - ids)
                    rows.where(trace_id: row[:trace_id]).update(field => value)
                    record_reference_change(view: view, changes: changes, row: row, field: field, value: value)
                  end
                end
                children = rows.where(parent_id: ids)
                children.select(:trace_id, :parent_id).each do |row|
                  record_reference_change(view: view, changes: changes, row: row, field: :parent_id, value: nil)
                end
                children.update(parent_id: nil)
              end

              # Advance the comparison value only for a link we actually read.
              # A different writer's link change must still conflict on save.
              def record_reference_change(view:, changes:, row:, field:, value:)
                id = row[:trace_id]
                prior = changes[id] || view.rows[id]
                changes[id] = prior.merge(field => value) if prior && prior[field] == row[field]
              end

              def persist_link(db:, rows:, pair:, delta:, policy:, expected:)
                endpoints = rows.where(trace_id: pair, id: expected).select_hash(:trace_id, :associated_traces)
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

              def acknowledge_changes(snapshot:, changes:, counts:, policy:)
                changes.each_value(&:freeze)
                @view.update do |current|
                  next current unless current.submitted.equal?(snapshot)

                  dirty = current.dirty.dup
                  snapshot.dirty.each do |id|
                    dirty.delete(id) if snapshot.traces[id].equal?(current.traces[id])
                  end
                  rows = current.rows.updated(entries: changes)
                  snapshot.deleted.each { |id| rows.remove!(id: id) }
                  updated = current.with(rows: rows, dirty: dirty, deleted: current.deleted - snapshot.deleted,
                                         evictions: current.evictions - snapshot.evictions, delete_owner: false, submitted: nil)
                  next updated if counts.empty?

                  acknowledge_links(view: updated, snapshot: snapshot, counts: counts, policy: policy)
                end
              end

              def acknowledge_links(view:, snapshot:, counts:, policy:)
                links = view.links.dup
                traces = view.traces.dup
                associations = view.associations.dup
                counts.each do |pair, count|
                  next unless links.key?(pair)

                  remaining = links.delete(pair) - snapshot.links.fetch(pair)
                  links[pair] = remaining if remaining.positive?
                  apply_link(traces: traces, associations: associations, pair: pair, count: count + remaining, policy: policy)
                end
                view.with(traces: traces, associations: associations, links: links)
              end
            end
          end
        end
      end
    end
  end
end
