# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/helpers/trace_scope'
require 'legion/extensions/agentic/memory/trace/helpers/maintenance_window'
require 'legion/extensions/agentic/memory/trace/quota'
require 'legion/extensions/agentic/memory/trace/helpers/store_compatibility'
require 'legion/extensions/agentic/memory/trace/helpers/hot_tier'
require 'legion/logging'
require 'legion/json'
require 'legion/data'
require 'legion/extensions/agentic/memory/settings'
require 'legion/extensions/agentic/memory/trace/helpers/trace'
require 'legion/extensions/agentic/memory/trace/storage_error'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            # Write-through durable store backed by Legion::Data (PostgreSQL or MySQL).
            # All writes go directly to the database — no in-memory dirty tracking, no flush.
            # Scoped by tenant_id and agent_id so multiple agents can share the same DB tables safely.
            class PostgresStore
              include Legion::Extensions::Agentic::Memory::Trace::Helpers::StoreCompatibility
              include Legion::Extensions::Agentic::Memory::Trace::Helpers::MaintenanceWindow::Slices
              include Legion::Logging::Helper
              include Legion::Data::Helper

              MAINTENANCE_FIELDS = %i[id trace_id agent_id tenant_id partition_id trace_type domain_tags unresolved strength peak_strength base_decay_rate
                                      emotional_intensity last_reinforced last_decayed reinforcement_count storage_tier created_at].freeze
              # Retain the SQL comparison fields without exposing the row ID
              # or copying large payloads and associations into a timer job.
              class MaintenanceRecord < Hash
                attr_reader :source, :database

                def initialize(row:, **)
                  super()
                  @database = row.class.db
                  @source = row.values.transform_values(&:freeze).freeze
                  merge!(@source.except(:id, :agent_id, :tenant_id, :domain_tags))
                  self[:trace_type] = self[:trace_type].to_sym
                  self[:storage_tier] = self[:storage_tier]&.to_sym
                  freeze
                end
              end
              private_constant :MAINTENANCE_FIELDS, :MaintenanceRecord

              MUTABLE_FIELDS = %i[
                trace_type content content_payload significance confidence associations associated_traces domain_tags
                strength peak_strength base_decay_rate emotional_valence emotional_intensity origin source_agent_id
                storage_tier last_reinforced last_decayed reinforcement_count unresolved consolidation_candidate
                parent_trace_id child_trace_ids encryption_key_id created_at accessed_at
              ].freeze

              def initialize(tenant_id: Legion::Extensions::Agentic::Memory.settings[:tenant_id], agent_id: nil, **)
                agent_id = Legion::Extensions::Agentic::Memory.settings[:agent_id] if agent_id.nil?
                Legion::Extensions::Agentic::Memory::Validation.identifier!(value: agent_id, name: :agent_id)
                Legion::Extensions::Agentic::Memory::Validation.identifier!(value: tenant_id, name: :tenant_id) unless tenant_id.nil?
                @tenant_id = tenant_id.to_s.dup.freeze unless tenant_id.nil?
                @agent_id = agent_id.to_s.dup.freeze
                @cursors = Concurrent::Map.new
              end

              def partition_id(**) = @agent_id.to_s

              # Store (upsert) a trace by trace_id.
              # Returns the trace_id on success, nil if the DB is not ready.
              def write_trace(trace:, **)
                return if trace[:trace_id].nil?
                return unless Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.public_trace?(trace: trace)

                return nil unless db_ready?

                normalized_trace = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.normalize_trace_affect(trace)
                row = serialize_trace(normalized_trace)
                return unless persist_public_trace(row: row)

                if Legion::Extensions::Agentic::Memory::Trace::Helpers::HotTier.available?
                  Legion::Extensions::Agentic::Memory::Trace::Helpers::HotTier.cache_trace(normalized_trace, tenant_id: @tenant_id, agent_id: @agent_id)
                end
                normalized_trace[:trace_id]
              rescue IOError, Sequel::Error, SystemCallError, Legion::JSON::ParseError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_shared_write)
                nil
              end

              # The SQL row remains authoritative even when an old cache entry
              # exists for an erased trace or was decoded with missing tags.
              def trace(trace_id:, **)
                return if trace_id.nil?
                return unless db_ready?

                row = Legion::Data::Model::Memory::Trace.where(agent_id: @agent_id, tenant_id: @tenant_id, trace_id: trace_id).first
                return unless row && public_tags?(row: row)

                result = deserialize_trace(row)
                return result unless Legion::Extensions::Agentic::Memory::Trace::Helpers::HotTier.available?

                cached = Legion::Extensions::Agentic::Memory::Trace::Helpers::HotTier.fetch_trace(
                  trace_id, tenant_id: @tenant_id, agent_id: @agent_id
                )
                return cached if result.eql?(cached)

                Legion::Extensions::Agentic::Memory::Trace::Helpers::HotTier.cache_trace(result, tenant_id: @tenant_id, agent_id: @agent_id)
                result
              rescue IOError, Sequel::Error, SystemCallError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_shared_lookup)
                nil
              end

              alias retrieve get

              def traces_by_type(type:,
                                 limit: Legion::Extensions::Agentic::Memory.settings[:trace_query][:type_limit],
                                 min_strength: Legion::Extensions::Agentic::Memory.settings[:trace_query][:filter_min_strength], **)
                return [] unless db_ready?

                selected_traces(rows: Legion::Data::Model::Memory::Trace.where(agent_id: @agent_id, tenant_id: @tenant_id).where(trace_type: type.to_s),
                                min_strength: min_strength, limit: limit)
              end

              def traces_by_domain(domain_tag:,
                                   min_strength: Legion::Extensions::Agentic::Memory.settings[:trace_query][:filter_min_strength],
                                   limit: Legion::Extensions::Agentic::Memory.settings[:trace_query][:sql_domain_limit],
                                   contact: nil, **)
                return [] unless contact.nil?
                return [] unless db_ready?

                rows = Legion::Data::Model::Memory::Trace.where(agent_id: @agent_id, tenant_id: @tenant_id)
                # A malformed legacy tag must not prevent valid neighbors from
                # being returned. Filter before limiting on every SQL adapter.
                selected_traces(rows: rows, min_strength: min_strength, limit: limit, domain_tag: domain_tag.to_s)
              end

              # Read both directions of the link. Constrain the link and both
              # endpoints to this public view before selecting the strongest rows.
              def associated_traces(trace_id:,
                                    min_strength: Legion::Extensions::Agentic::Memory.settings[:trace_query][:filter_min_strength],
                                    limit: Legion::Extensions::Agentic::Memory.settings[:trace_query][:association_limit],
                                    **)
                return [] unless db_ready?

                origin = Legion::Data::Model::Memory::Trace.where(agent_id: @agent_id, tenant_id: @tenant_id, trace_id: trace_id).first
                return [] unless origin && public_tags?(row: origin)

                links = Legion::Data::Model::Memory::Association.where(tenant_id: @tenant_id)
                outgoing = links.where(trace_id_a: trace_id).select(:trace_id_b)
                incoming = links.where(trace_id_b: trace_id).select(:trace_id_a)
                rows = Legion::Data::Model::Memory::Trace.where(agent_id: @agent_id, tenant_id: @tenant_id)
                rows = rows.exclude(trace_id: trace_id).where(Sequel.|({ trace_id: outgoing }, { trace_id: incoming }))
                selected_traces(rows: rows, min_strength: min_strength, limit: limit)
              rescue IOError, Sequel::Error, SystemCallError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_shared_associations)
                []
              end

              alias retrieve_associated associated_traces

              def all_traces(min_strength: 0.0, **)
                return [] unless db_ready?

                selected_traces(rows: Legion::Data::Model::Memory::Trace.where(agent_id: @agent_id, tenant_id: @tenant_id), min_strength: min_strength,
                                limit: nil)
              end

              # Never upsert a deleted trace or replay a stale payload over
              # a foreground edit. Call the policy outside any transaction.
              def maintain_batch(traces:, **)
                raise IOError, 'shared memory unavailable' unless db_ready?

                counts = { updated: 0, removed: 0 }
                traces.each do |trace|
                  next unless trace.is_a?(MaintenanceRecord)

                  delta = yield trace
                  next unless delta && trace.database.equal?(Legion::Data::Model::Memory::Trace.db)

                  target = maintenance_rows.where(trace.source)
                  if delta == :prune
                    next unless prune_maintenance_trace(target: target, trace_id: trace[:trace_id])

                    counts[:removed] += 1
                  else
                    columns = map_update_fields(delta.slice(:strength, :last_decayed, :storage_tier))
                    next if columns.empty? || target.update(columns).zero?

                    counts[:updated] += 1
                  end
                  Legion::Extensions::Agentic::Memory::Trace::Helpers::HotTier.evict_trace(
                    trace[:trace_id], tenant_id: @tenant_id, agent_id: @agent_id
                  )
                end
                counts
              end

              def delete_trace(trace_id:, eviction: false, **)
                return if trace_id.nil?
                return unless db_ready?

                deleted = Legion::Data::Model::Memory::Trace.db.transaction do
                  rows = Legion::Data::Model::Memory::Trace.where(agent_id: @agent_id, tenant_id: @tenant_id, trace_id: trace_id)
                  rows = Legion::Extensions::Agentic::Memory::Trace::Quota.evictable_rows(rows: rows) if eviction
                  row = rows.for_update.select(:id, :domain_tags, :trace_type, :unresolved).first
                  next unless row && public_tags?(row: row)
                  next unless rows.where(id: row[:id], domain_tags: row[:domain_tags]).delete == 1

                  links = Legion::Data::Model::Memory::Association.where(tenant_id: @tenant_id)
                  links.where(Sequel.|({ trace_id_a: trace_id }, { trace_id_b: trace_id })).delete
                  1
                end
                if deleted && Legion::Extensions::Agentic::Memory::Trace::Helpers::HotTier.available?
                  Legion::Extensions::Agentic::Memory::Trace::Helpers::HotTier.evict_trace(trace_id, tenant_id: @tenant_id, agent_id: @agent_id)
                end
                deleted
              rescue IOError, Sequel::Error, SystemCallError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_shared_delete)
                nil
              end

              # Partial update of a trace by trace_id.
              # Evicts the hot-tier entry so a stale cached version cannot be served.
              def update(trace_id, **fields) = update_trace(trace_id: trace_id, fields: fields)

              def update_trace(trace_id:, fields:, **)
                return if trace_id.nil?
                return unless db_ready?
                return unless fields.is_a?(Hash) && !fields.empty? && (fields.keys - MUTABLE_FIELDS).empty?
                return unless Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.public_tags?(tags: fields[:domain_tags])

                updated = Legion::Data::Model::Memory::Trace.db.transaction do
                  rows = Legion::Data::Model::Memory::Trace.where(agent_id: @agent_id, tenant_id: @tenant_id, trace_id: trace_id)
                  prior = rows.for_update.first
                  next unless prior && public_tags?(row: prior)

                  changes = map_update_fields(fields)
                  store_children_in_metadata(row: changes, prior: prior) if changes.key?(:child_trace_ids)
                  rows.where(id: prior[:id], domain_tags: prior[:domain_tags]).update(changes)
                end
                if updated && Legion::Extensions::Agentic::Memory::Trace::Helpers::HotTier.available?
                  Legion::Extensions::Agentic::Memory::Trace::Helpers::HotTier.evict_trace(trace_id, tenant_id: @tenant_id, agent_id: @agent_id)
                end
                updated
              rescue IOError, Sequel::Error, SystemCallError, Legion::JSON::ParseError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_shared_update)
                nil
              end

              def record_coactivation!(trace_id_a:, trace_id_b:, **)
                ids = [trace_id_a, trace_id_b]
                return false if ids.any?(&:nil?) || trace_id_a == trace_id_b
                return false unless db_ready?

                Legion::Data::Model::Memory::Trace.db.transaction do
                  # Lock in a stable order. A caller using the old positional
                  # protocol must pass the same ownership checks as a runner.
                  rows = Legion::Data::Model::Memory::Trace.where(agent_id: @agent_id, tenant_id: @tenant_id, trace_id: ids)
                  endpoints = rows.select(:trace_id, :domain_tags, :trace_type, :unresolved, :origin, :content).order(:trace_id).for_update.all
                  next false unless endpoints.size == 2 && endpoints.all? { |row| public_tags?(row: row) }

                  now = Time.now.utc
                  key = { trace_id_a: trace_id_a, trace_id_b: trace_id_b, tenant_id: @tenant_id }
                  updated = Legion::Data::Model::Memory::Association.where(key).update(coactivation_count: Sequel[:coactivation_count] + 1, updated_at: now)
                  next true if updated.positive?

                  Legion::Data::Model::Memory::Association.insert(key.merge(coactivation_count: 1, linked: false, created_at: now, updated_at: now))
                  true
                end
              rescue IOError, Sequel::Error, SystemCallError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_shared_link)
                false
              end

              # Legacy ID-only callers use the same scoped association lookup.
              def associations_for(trace_id, **)
                associated_traces(trace_id: trace_id, limit: nil).map { |row| row[:trace_id] }
              end

              # BFS traversal starting from start_id.
              # Returns an array of { trace_id:, depth:, path: } hashes.
              def walk_associations(start_id:, max_hops: nil, min_strength: nil, **)
                query = Legion::Extensions::Agentic::Memory.settings[:trace_query]
                Legion::Extensions::Agentic::Memory::Validation.trace_query!(trace_query: query)
                max_hops = query[:max_hops] if max_hops.nil?
                min_strength = query[:min_strength] if min_strength.nil?
                results = []
                visited = Set.new([start_id])
                frontier = [[start_id]]

                max_hops.times do |depth|
                  break if frontier.empty?

                  frontier = frontier.flat_map do |path|
                    neighbors = associated_traces(trace_id: path.last, min_strength: min_strength, limit: nil)
                    neighbors.filter_map do |neighbor|
                      id = neighbor[:trace_id]
                      next unless visited.add?(id)

                      next_path = path + [id]
                      results << { trace_id: id, depth: depth + 1, path: next_path }
                      next_path
                    end
                  end
                end
                results
              end

              # Quota enforces one view-wide cap. Explicit maintenance calls can
              # further restrict the eligible candidates to a specific type.
              def delete_lowest_confidence(count:, trace_type: nil, **)
                evict_traces(order: :confidence, count: count, trace_type: trace_type)
              end

              def delete_least_recently_used(count:, trace_type: nil, **)
                evict_traces(order: :last_reinforced, count: count, trace_type: trace_type)
              end

              def firmware_traces(**)
                traces_by_type(type: :firmware)
              end

              def count(**)
                return 0 unless db_ready?

                visible_count
              rescue IOError, Sequel::Error, SystemCallError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_shared_count)
                0
              end

              def quota_count(**)
                raise IOError, 'shared memory unavailable' unless db_ready?

                visible_count
              end

              # No-op — this store is write-through; nothing to flush.
              def flush(**); end

              # Returns true when both required tables exist and the user has INSERT privilege on both.
              def db_ready?(**)
                connection = data_connection
                return false unless connection && data_connected?

                require 'legion/data/models/memory/trace'
                require 'legion/data/models/memory/association'
                return false unless Legion::Data::Model::Memory::Trace.db.equal?(connection) && Legion::Data::Model::Memory::Association.db.equal?(connection)
                return false unless data_can_write?(Legion::Data::Model::Memory::Trace.table_name) &&
                                    data_can_write?(Legion::Data::Model::Memory::Association.table_name)

                # Recheck the live schema without fetching rows. Preserve an
                # outer transaction if the database lost a required table.
                Legion::Data::Model::Memory::Trace.db.transaction(savepoint: :only) do
                  Legion::Data::Model::Memory::Trace.select(:trace_id, :tenant_id).columns!
                  Legion::Data::Model::Memory::Association.select(:trace_id_a, :tenant_id).columns!
                end
                true
              rescue IOError, Sequel::Error, SystemCallError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_shared_readiness)
                false
              end

              private

              def maintenance_rows
                Legion::Data::Model::Memory::Trace.where(agent_id: @agent_id, tenant_id: @tenant_id)
                                                  .exclude(trace_id: nil).exclude(trace_type: 'operational_fault')
              end

              def maintenance_page(cursor:, limit:, **)
                raise IOError, 'shared memory unavailable' unless db_ready?

                rows = maintenance_rows
                finish = cursor ? cursor.fetch(:finish) : rows.order(Sequel.desc(:id)).get(:id)
                return [[], nil, 0] unless finish

                window = rows.where(Sequel[:id] <= finish)
                window = window.where(Sequel[:id] > cursor.fetch(:after)) if cursor
                page = window.select(*MAINTENANCE_FIELDS).order(:id).limit(limit).all
                following = { after: page.last[:id], finish: finish }.freeze if page.size == limit && page.last[:id] < finish
                records = page.filter_map do |row|
                  # Charge protected rows without loading their payloads.
                  next if row[:unresolved] || row[:trace_type] == 'firmware'
                  next if row[:partition_id] && row[:partition_id] != @agent_id
                  next unless public_tags?(row: row)

                  MaintenanceRecord.new(row: row)
                end
                [records, following, page.size]
              end

              def prune_maintenance_trace(target:, trace_id:)
                target.db.transaction do
                  next false unless target.delete == 1

                  Legion::Data::Model::Memory::Association.where(tenant_id: @tenant_id)
                                                          .where(Sequel.|({ trace_id_a: trace_id }, { trace_id_b: trace_id })).delete
                  true
                end
              end

              def visible_count
                visible = 0
                Legion::Data::Model::Memory::Trace.where(agent_id: @agent_id, tenant_id: @tenant_id)
                                                  .exclude(trace_id: nil).select(:id, :domain_tags, :trace_type, :unresolved).each do |row|
                  visible += 1 if public_tags?(row: row)
                end
                visible
              end

              def evict_traces(order:, count:, trace_type:)
                return [] unless count.is_a?(Integer) && count.positive? && db_ready?

                rows = Legion::Data::Model::Memory::Trace.where(agent_id: @agent_id, tenant_id: @tenant_id).exclude(trace_id: nil)
                rows = Legion::Extensions::Agentic::Memory::Trace::Quota.evictable_rows(rows: rows)
                rows = rows.where(trace_type: trace_type.to_s) unless trace_type.nil?
                ids = []
                fallback = order == :confidence ? 0.0 : Time.at(0).utc
                rows.select(:id, :trace_id, :domain_tags, :trace_type, :unresolved).order(Sequel.function(:coalesce, order, fallback), :trace_id).each do |row|
                  next unless public_tags?(row: row)

                  ids << row[:trace_id]
                  break if ids.size == count
                end
                ids.select { |id| delete_trace(trace_id: id, eviction: true) == 1 }
              rescue IOError, Sequel::Error, SystemCallError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_shared_eviction)
                []
              end

              # A conflict with a different owner must not become an update.
              # The unique index also arbitrates concurrent first writes.
              def persist_public_trace(row:)
                Legion::Data::Model::Memory::Trace.db.transaction do
                  target = Legion::Data::Model::Memory::Trace.where(
                    agent_id: @agent_id, tenant_id: @tenant_id, trace_id: row[:trace_id], partition_id: row[:partition_id]
                  )
                  prior = target.for_update.first
                  next false if prior && !public_tags?(row: prior)

                  store_children_in_metadata(row: row, prior: prior)
                  if prior
                    changes = row.except(:agent_id, :tenant_id, :trace_id, :partition_id)
                    next target.where(id: prior[:id], domain_tags: prior[:domain_tags]).update(changes) == 1
                  end

                  if Legion::Data::Model::Memory::Trace.db.adapter_scheme == :mysql2
                    Legion::Data::Model::Memory::Trace.insert(row)
                    next true
                  end

                  inserted = target.insert_conflict(target: :trace_id).returning(:trace_id).insert(row)
                  inserted.one? && inserted.first[:trace_id] == row[:trace_id]
                end
              end

              def public_tags?(row:, domain_tag: nil)
                raw = row[:domain_tags]
                tags = raw.nil? ? [] : Legion::JSON.load(raw)
                return false unless tags.is_a?(Array) && Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.public_tags?(tags: tags)

                return false if row[:trace_type] == 'operational_fault'

                if row[:trace_type] == 'episodic' && tags.size == 2 && tags.first == 'error' && (row[:unresolved] || tags.last == 'unknown')
                  # Narrow projections fetch the legacy envelope only for plausible
                  # candidates, never the rest of the maintenance page.
                  fields = row.values
                  unless fields.key?(:content)
                    fields = maintenance_rows.where(row.values.slice(:id, :domain_tags, :trace_type, :unresolved))
                                             .naked.select(:origin, :content).first
                    return false unless fields
                  end
                  trace = { domain_tags: tags, trace_type: row[:trace_type], origin: fields[:origin],
                            unresolved: row[:unresolved], content: parse_json_or_raw(fields[:content]) }
                  return false if Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.operational_trace?(trace: trace)
                end

                domain_tag.nil? || tags.include?(domain_tag)
              rescue Legion::JSON::ParseError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_shared_tags)
                false
              end

              # Never let a stronger private row consume a public result slot.
              def selected_traces(rows:, min_strength:, limit:, domain_tag: nil)
                return [] if limit && limit <= 0

                ordered = rows.exclude(trace_id: nil).where { strength >= min_strength }.order(Sequel.desc(:strength), :trace_id)
                traces = []
                ordered.each do |row|
                  next unless public_tags?(row: row, domain_tag: domain_tag)

                  traces << deserialize_trace(row)
                  break if limit && traces.size >= limit
                end
                traces
              rescue IOError, Sequel::Error, SystemCallError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_shared_selection)
                []
              end

              # Published shared schemas have a metadata column. Retain the
              # dedicated child-ID column where deployments already provide it.
              def store_children_in_metadata(row:, prior:)
                return if Legion::Data::Model::Memory::Trace.columns.include?(:child_trace_ids)

                raw = prior && prior[:metadata]
                metadata = raw.nil? ? {} : Legion::JSON.load(raw)
                raise IOError, 'invalid trace metadata' unless metadata.is_a?(Hash)

                children = Legion::JSON.load(row.delete(:child_trace_ids))
                row[:metadata] = Legion::JSON.dump(metadata.merge(child_trace_ids: children))
              end

              def child_ids(row:)
                return parse_json_array(row[:child_trace_ids]) if row.values.key?(:child_trace_ids)

                metadata = parse_json_or_raw(row[:metadata])
                return [] unless metadata.is_a?(Hash) && metadata[:child_trace_ids].is_a?(Array)

                metadata[:child_trace_ids]
              end

              def serialize_trace(trace)
                payload = trace[:content_payload] || trace[:content]
                tags    = trace[:domain_tags]
                assocs  = trace[:associated_traces]
                conf    = trace[:confidence]
                ev      = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.normalize_emotional_valence(trace[:emotional_valence])
                intensity = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.normalize_emotional_intensity(trace[:emotional_intensity])

                {
                  trace_id:                trace[:trace_id],
                  agent_id:                @agent_id,
                  tenant_id:               @tenant_id,
                  trace_type:              sanitize_pg_string(trace[:trace_type].to_s),
                  content:                 sanitize_pg_string(payload.is_a?(Hash) || payload.is_a?(Array) ? Legion::JSON.dump(payload) : payload.to_s),
                  significance:            conf,
                  confidence:              conf,
                  associations:            sanitize_pg_string(assocs.is_a?(Array) ? Legion::JSON.dump(assocs) : '[]'),
                  domain_tags:             sanitize_pg_string(tags.is_a?(Array) ? Legion::JSON.dump(tags) : nil),
                  strength:                trace[:strength],
                  peak_strength:           trace[:peak_strength],
                  base_decay_rate:         trace[:base_decay_rate],
                  emotional_valence:       ev,
                  emotional_intensity:     intensity,
                  origin:                  sanitize_pg_string(trace[:origin].to_s),
                  source_agent_id:         sanitize_pg_string(trace[:source_agent_id]),
                  storage_tier:            sanitize_pg_string(trace[:storage_tier].to_s),
                  last_reinforced:         trace[:last_reinforced],
                  last_decayed:            trace[:last_decayed],
                  reinforcement_count:     trace[:reinforcement_count],
                  unresolved:              trace[:unresolved]              || false,
                  consolidation_candidate: trace[:consolidation_candidate] || false,
                  parent_trace_id:         sanitize_pg_string(trace[:parent_trace_id]),
                  encryption_key_id:       sanitize_pg_string(trace[:encryption_key_id]),
                  partition_id:            sanitize_pg_string(trace[:partition_id]),
                  child_trace_ids:         sanitize_pg_string(trace[:child_trace_ids].is_a?(Array) ? Legion::JSON.dump(trace[:child_trace_ids]) : '[]'),
                  created_at:              trace[:created_at] || Time.now.utc,
                  accessed_at:             Time.now.utc
                }
              end

              def deserialize_trace(row)
                content = parse_json_or_raw(row[:content])
                {
                  trace_id:                row[:trace_id],
                  trace_type:              row[:trace_type]&.to_sym,
                  content_payload:         content,
                  content:                 content,
                  strength:                row[:strength],
                  peak_strength:           row[:peak_strength],
                  base_decay_rate:         row[:base_decay_rate],
                  emotional_valence:       row[:emotional_valence].to_f,
                  emotional_intensity:     row[:emotional_intensity],
                  domain_tags:             parse_json_array(row[:domain_tags]),
                  origin:                  row[:origin]&.to_sym,
                  source_agent_id:         row[:source_agent_id],
                  created_at:              row[:created_at],
                  last_reinforced:         row[:last_reinforced],
                  last_decayed:            row[:last_decayed],
                  reinforcement_count:     row[:reinforcement_count],
                  confidence:              row[:confidence],
                  storage_tier:            row[:storage_tier]&.to_sym,
                  partition_id:            row[:partition_id],
                  encryption_key_id:       row[:encryption_key_id],
                  associated_traces:       parse_json_array(row[:associations]),
                  parent_trace_id:         row[:parent_trace_id],
                  child_trace_ids:         child_ids(row: row),
                  unresolved:              row[:unresolved]              || false,
                  consolidation_candidate: row[:consolidation_candidate] || false
                }
              end

              # Map keyword fields for partial updates, translating to DB column names.
              def map_update_fields(fields)
                mapping = {
                  content_payload:   :content,
                  associated_traces: :associations,
                  parent_trace_id:   :parent_trace_id,
                  child_trace_ids:   :child_trace_ids
                }

                fields.each_with_object({}) do |(k, v), row|
                  col = mapping.key?(k) ? mapping[k] : k
                  next if col.nil?

                  row[col] = case col
                             when :content
                               sanitize_pg_string(v.is_a?(Hash) || v.is_a?(Array) ? Legion::JSON.dump(v) : v.to_s)
                             when :associations, :child_trace_ids
                               sanitize_pg_string(v.is_a?(Array) ? Legion::JSON.dump(v) : '[]')
                             when :domain_tags
                               sanitize_pg_string(v.is_a?(Array) ? Legion::JSON.dump(v) : nil)
                             when :trace_type, :origin, :storage_tier
                               sanitize_pg_string(v.to_s)
                             else
                               v
                             end
                end
              end

              def parse_json_or_raw(raw)
                return raw unless raw.is_a?(String)

                stripped = raw.strip
                return raw unless (stripped.start_with?('{') && stripped.end_with?('}')) ||
                                  (stripped.start_with?('[') && stripped.end_with?(']'))

                parsed = Legion::JSON.load(stripped)
                parsed.is_a?(Hash) || parsed.is_a?(Array) ? parsed : raw
              rescue Legion::JSON::ParseError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_shared_payload)
                raw
              end

              def parse_json_array(raw)
                return [] if raw.nil? || !raw.is_a?(String) || raw.strip.empty?

                stripped = raw.strip
                return [] unless stripped.start_with?('[') && stripped.end_with?(']')

                result = Legion::JSON.load(stripped)
                result.is_a?(Array) ? result : []
              rescue Legion::JSON::ParseError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_shared_array)
                []
              end

              def sanitize_pg_string(value)
                return value unless value.is_a?(String)

                value.delete("\x00")
              end
            end
          end
        end
      end
    end
  end
end
