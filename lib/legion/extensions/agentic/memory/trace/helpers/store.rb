# frozen_string_literal: true

require 'time'
require 'legion/extensions/agentic/memory/trace/helpers/store_state'
require 'legion/logging'
require 'legion/json'
require 'legion/json/helper'
require 'legion/extensions/agentic/memory/settings'
require 'legion/extensions/agentic/memory/trace/storage_error'
require 'legion/extensions/agentic/memory/trace/helpers/local_persistence'
require 'legion/extensions/agentic/memory/trace/helpers/trace_scope'
require 'legion/extensions/agentic/memory/trace/helpers/trace_receipt'
require 'legion/extensions/agentic/memory/trace/helpers/maintenance'
require 'legion/extensions/agentic/memory/trace/helpers/maintenance_window'
require 'legion/extensions/agentic/memory/trace/helpers/dream_window'
require 'legion/extensions/agentic/memory/trace/helpers/store_compatibility'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            # Public stores may run in memory. Private views are always bound to
            # a verified owner and a specific Legion::Data::Local partition.
            class Store
              include Legion::Extensions::Agentic::Memory::Trace::Helpers::StoreCompatibility
              include Legion::Logging::Helper
              include Legion::JSON::Helper
              include Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence

              include Legion::Extensions::Agentic::Memory::Trace::Helpers::Maintenance
              include Legion::Extensions::Agentic::Memory::Trace::Helpers::MaintenanceWindow
              include Legion::Extensions::Agentic::Memory::Trace::Helpers::DreamWindow

              attr_reader :partition_id, :identity

              def initialize(partition_id: nil, identity: nil, selection: {}, **)
                partition_id = Legion::Extensions::Agentic::Memory.settings[:agent_id] if partition_id.nil?
                @scope = Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.new(agent_id: partition_id, identity: identity)
                raise ArgumentError, 'invalid private trace scope' if identity && !@scope.valid?

                @partition_id = @scope.agent_id
                @identity = @scope.identity
                @selection = selection
                prepare_dream_window if @selection[:dream]
                @cursors = Concurrent::Map.new
                policy = Legion::Extensions::Agentic::Memory.settings[:trace]
                Legion::Extensions::Agentic::Memory::Validation.trace!(trace: policy)
                @page_size = policy[:local_batch_size]
                initial = View.new(traces: Index.new(entries: {}, page_size: @page_size), associations: {},
                                   rows: Index.new(entries: {}, page_size: @page_size), dirty: Set.new, deleted: Set.new,
                                   evictions: Set.new, links: {}, delete_owner: false, submitted: nil, committing: nil)
                @view = Concurrent::AtomicReference.new(initial)
                @local_db = Legion::Extensions::Agentic::Memory::Trace.local_database
                load_from_local
              end

              def traces(**) = @view.get.traces.to_h
              def associations(**) = @view.get.associations

              def write_trace(trace:, **)
                return if Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.operational_trace?(trace: trace)

                normalized = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.normalize_trace_affect(trace)
                normalized[:partition_id] ||= @partition_id
                raise ArgumentError, 'mismatched trace owner' unless @scope.permits?(tags: normalized[:domain_tags])
                raise ArgumentError, 'mismatched trace partition' if (@identity || @local_db) && normalized[:partition_id].to_s != @partition_id

                record = Record.new(fields: normalized)
                id = record.fetch(:trace_id)
                @view.update do |current|
                  if current.removing?(id: id) || (trace.is_a?(Record) && !trace.version.equal?(current.traces[id]&.version))
                    raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict, 'trace changed since read'
                  end

                  dirty = @local_db ? current.dirty | [id] : current.dirty
                  current.with(traces: current.traces.updated(entries: { id => record }), dirty: dirty,
                               deleted: current.deleted - [id], evictions: current.evictions - [id])
                end
                id
              end

              def trace(trace_id:, **)
                @view.get.traces[trace_id]&.detached
              end

              def delete_trace(trace_id:, **)
                delete_many(trace_ids: [trace_id])
              end

              def delete_many(trace_ids:, **)
                requested = trace_ids.to_set
                removed = 0
                @view.update do |current|
                  ids = requested.select { |id| current.traces.key?(id: id) }.to_set
                  return 0 if ids.empty?

                  removed = ids.size
                  without_traces(view: current, ids: ids, stage: true)
                end
                removed
              end

              def delete_least_recently_used(count:, trace_type: nil, **)
                delete_ranked(count: count, trace_type: trace_type, eviction: :lru)
              end

              def delete_lowest_confidence(count:, trace_type: nil, **)
                delete_ranked(count: count, trace_type: trace_type, eviction: :lowest_confidence)
              end

              def traces_by_type(type:,
                                 min_strength: Legion::Extensions::Agentic::Memory.settings[:trace_query][:filter_min_strength],
                                 limit: Legion::Extensions::Agentic::Memory.settings[:trace_query][:type_limit], **)
                snapshot = @view.get.traces.values
                snapshot.select { |t| t[:trace_type] == type && t[:strength] >= min_strength }
                        .sort_by { |t| -t[:strength] }
                        .first(limit)
              end

              def traces_by_domain(domain_tag:,
                                   min_strength: Legion::Extensions::Agentic::Memory.settings[:trace_query][:filter_min_strength],
                                   limit: Legion::Extensions::Agentic::Memory.settings[:trace_query][:domain_limit], contact: nil, **)
                snapshot = @view.get.traces.values
                unless contact.nil?
                  receipt = Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceReceipt
                  return [] unless receipt.valid_contact?(contact: contact, identity: identity, domain_tag: domain_tag)

                  snapshot = snapshot.select { |trace| receipt.matches_contact?(trace: trace, identity: identity, contact: contact) }
                                     .uniq { |trace| trace[:content_payload][:event_id] }
                end
                matches = snapshot.select { |t| t[:domain_tags].include?(domain_tag) && t[:strength] >= min_strength }
                                  .sort_by { |t| -t[:strength] }
                limit ? matches.first(limit) : matches
              end

              def associated_traces(trace_id:,
                                    min_strength: Legion::Extensions::Agentic::Memory.settings[:trace_query][:filter_min_strength],
                                    limit: Legion::Extensions::Agentic::Memory.settings[:trace_query][:association_limit],
                                    **)
                snapshot = @view.get.traces
                trace = snapshot[trace_id]
                return [] unless trace

                associated = trace[:associated_traces].filter_map { |id| snapshot[id] }
                associated
                  .select { |t| t[:strength] >= min_strength }
                  .sort_by { |t| -t[:strength] }
                  .first(limit)
              end

              def record_coactivation!(trace_id_a:, trace_id_b:, **)
                return if trace_id_a == trace_id_b

                policy = Legion::Extensions::Agentic::Memory.settings[:trace]

                Legion::Extensions::Agentic::Memory::Validation.trace!(trace: policy)

                pair = [trace_id_a, trace_id_b].map { |id| id.dup.freeze }.sort.freeze
                @view.update do |current|
                  return false if pair.any? { |id| current.removing?(id: id) }
                  return false unless current.traces.key?(id: trace_id_a) && current.traces.key?(id: trace_id_b)

                  total = current.associations.dig(trace_id_a, trace_id_b).to_i + 1
                  links = @local_db ? current.links.merge(pair => current.links.fetch(pair, 0) + 1) : current.links
                  traces = current.traces.dup
                  associations = current.associations.dup
                  apply_link(traces: traces, associations: associations, pair: pair, count: total, policy: policy)
                  current.with(traces: traces, associations: associations, links: links)
                end
                true
              end

              def all_traces(min_strength: 0.0, **)
                snapshot = @view.get.traces.values
                snapshot.select { |t| t[:strength] >= min_strength }
              end

              def count(**) = @view.get.traces.size

              def quota_count(**) = quota_traces(view: @view.get).size

              def total_bytes(**)
                view = @view.get
                quota_traces(view: view).sum { |trace| content_bytes(trace, view: view) }
              end

              def firmware_traces(**)
                traces_by_type(type: :firmware)
              end

              def flush(source_ids: [], before_trace_id: nil, **)
                return save_to_local unless @selection[:dream]

                save_to_local(source_ids: source_ids, before_trace_id: before_trace_id)
              end

              # Legacy snapshot callers supply their array positionally.
              def restore_traces(traces, **) = restore_traces!(traces: traces)

              def restore_traces!(traces:, **)
                return false if @identity

                current = @view.get
                return false if current.pending?

                snapshot = Array(traces).each_with_object({}) do |trace, memo|
                  return false unless trace.is_a?(Hash) && trace[:trace_id]

                  return false unless @scope.permits?(tags: trace[:domain_tags])
                  return false if trace[:partition_id] && trace[:partition_id].to_s != @partition_id
                  return false if Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.operational_trace?(trace: trace)

                  restored = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.normalize_trace_affect(trace)
                  restored[:partition_id] ||= @partition_id
                  record = Record.new(fields: restored)
                  memo[record[:trace_id]] = record
                end

                updated = current.with(traces: Index.new(entries: snapshot, page_size: @page_size), associations: {},
                                       deleted: (current.rows.keys - snapshot.keys).to_set,
                                       dirty: @local_db ? snapshot.keys.to_set : Set.new)
                return false unless @view.compare_and_set(current, updated)

                @local_db ? flush : true
              end

              def walk_associations(start_id:, max_hops: nil, min_strength: nil, **)
                query = Legion::Extensions::Agentic::Memory.settings[:trace_query]
                Legion::Extensions::Agentic::Memory::Validation.trace_query!(trace_query: query)
                max_hops = query[:max_hops] if max_hops.nil?
                min_strength = query[:min_strength] if min_strength.nil?
                return [] unless max_hops.positive?

                snapshot = @view.get.traces
                return [] unless snapshot.key?(id: start_id)

                results  = []
                visited  = Set.new([start_id])
                queue    = [[start_id, 0, [start_id]]]

                snapshot.size.times do
                  break if queue.empty?

                  current_id, depth, path = queue.shift
                  next unless (current = snapshot[current_id])

                  current[:associated_traces].each do |neighbor_id|
                    next if visited.include?(neighbor_id)

                    neighbor = snapshot[neighbor_id]
                    next unless neighbor
                    next unless neighbor[:strength] >= min_strength

                    visited << neighbor_id
                    neighbor_path = path + [neighbor_id]
                    results << { trace_id: neighbor_id, depth: depth + 1, path: neighbor_path }
                    queue << [neighbor_id, depth + 1, neighbor_path] if depth + 1 < max_hops
                  end
                end

                results
              end

              private

              def quota_traces(view:)
                view.traces.values.select { |trace| trace[:partition_id].to_s == @partition_id }
              end

              def delete_ranked(count:, trace_type:, eviction:)
                view = @view.get
                victims = Legion::Extensions::Agentic::Memory::Trace::Quota.candidates(
                  traces: quota_traces(view: view), count: count, eviction: eviction, trace_type: trace_type
                )
                stage_evictions(view: view, ids: victims.map { |trace| trace[:trace_id] })
              end

              # Never act on a ranking from a replaced view. A later sweep can
              # recompute it from current sizes and protection flags.
              def stage_evictions(view:, ids:)
                return [] if ids.empty?

                updated = without_traces(view: view, ids: ids.to_set, stage: true, quota: true)
                @view.compare_and_set(view, updated) ? ids : []
              end

              def without_traces(view:, ids:, stage: false, quota: false)
                traces = view.traces.dup
                associations = view.associations.dup
                ids.each do |id|
                  traces.remove!(id: id)
                  associations.delete(id)
                end
                traces.each do |id, trace|
                  next unless references_deleted?(trace: trace, ids: ids)

                  detached = trace.dup
                  Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.detach_references!(trace: detached, ids: ids)
                  traces[id] = Record.new(fields: detached)
                end
                associations.transform_values! do |neighbors|
                  neighbors.except(*ids).freeze
                end
                links = view.links.reject { |(a, b), _| ids.include?(a) || ids.include?(b) }
                # An insert can be on its way to SQLite without a row ID yet.
                pending = stage ? ids.select { |id| view.rows.key?(id: id) || view.submitted&.dirty&.include?(id) } : []
                view.with(traces: traces, associations: associations, links: links, dirty: view.dirty - ids,
                          deleted: view.deleted | pending, evictions: quota ? view.evictions | pending : view.evictions)
              end

              def references_deleted?(trace:, ids:)
                return true if ids.include?(trace[:parent_trace_id]) || ids.include?(trace[:parent_id])

                %i[associated_traces child_trace_ids child_ids].any? do |key|
                  values = trace[key]
                  values.is_a?(Array) && values.any? { |id| ids.include?(id) }
                end
              end

              # Sequel's SQLite default writes offsetless wall-clock values. Keep
              # the instant stable when the reader uses a different local zone.
              def serialize_timestamp(value)
                value.is_a?(Time) ? value.getutc.iso8601(6) : value
              end

              def content_bytes(trace, view:)
                id = trace[:trace_id]
                stored = view.rows[id] unless view.dirty.include?(id)
                stored ? stored.fetch(:content).bytesize : serialized_content(trace).bytesize
              end

              def serialized_content(trace)
                payload = trace.fetch(:content_payload) { trace[:content] }
                content = payload.is_a?(Hash) || payload.is_a?(Array) ? json_dump(payload) : payload.to_s
                content.dup.force_encoding('UTF-8').scrub.delete("\0")
              end

              def serialize_trace_for_db(trace)
                valence = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.normalize_emotional_valence(trace[:emotional_valence])
                {
                  trace_id:                trace[:trace_id],
                  trace_type:              trace[:trace_type].to_s,
                  content:                 serialized_content(trace),
                  strength:                trace[:strength],
                  peak_strength:           trace[:peak_strength],
                  base_decay_rate:         trace[:base_decay_rate],
                  emotional_valence:       valence.to_s,
                  emotional_intensity:     trace[:emotional_intensity],
                  domain_tags:             trace[:domain_tags].is_a?(Array) ? json_dump(trace[:domain_tags]) : nil,
                  origin:                  trace[:origin].to_s,
                  source_agent_id:         trace[:source_agent_id],
                  created_at:              serialize_timestamp(trace[:created_at]),
                  last_reinforced:         serialize_timestamp(trace[:last_reinforced]),
                  last_decayed:            serialize_timestamp(trace[:last_decayed]),
                  reinforcement_count:     trace[:reinforcement_count],
                  confidence:              trace[:confidence],
                  storage_tier:            trace[:storage_tier].to_s,
                  partition_id:            trace[:partition_id],
                  associated_traces:       trace[:associated_traces].is_a?(Array) ? json_dump(trace[:associated_traces]) : nil,
                  parent_id:               trace[:parent_trace_id] || trace[:parent_id],
                  child_ids:               (trace[:child_trace_ids] || trace[:child_ids]).then do |v|
                                             v.is_a?(Array) ? json_dump(v) : nil
                                           end,
                  unresolved:              trace[:unresolved] || false,
                  consolidation_candidate: trace[:consolidation_candidate] || false
                }
              end

              def deserialize_trace_from_db(row)
                content = parse_db_content(row[:content])
                {
                  trace_id:                row[:trace_id],
                  trace_type:              row[:trace_type]&.to_sym,
                  content_payload:         content,
                  content:                 content,
                  strength:                row[:strength],
                  peak_strength:           row[:peak_strength],
                  base_decay_rate:         row[:base_decay_rate],
                  emotional_valence:       deserialize_emotional_valence(row[:emotional_valence]),
                  emotional_intensity:     row[:emotional_intensity].to_f,
                  domain_tags:             parse_db_json(row[:domain_tags], 'domain_tags') { [] },
                  origin:                  row[:origin]&.to_sym,
                  source_agent_id:         row[:source_agent_id],
                  created_at:              row[:created_at],
                  last_reinforced:         row[:last_reinforced],
                  last_decayed:            row[:last_decayed],
                  reinforcement_count:     row[:reinforcement_count],
                  confidence:              row[:confidence],
                  storage_tier:            row[:storage_tier]&.to_sym,
                  partition_id:            row[:partition_id],
                  associated_traces:       parse_db_json(row[:associated_traces], 'associated_traces') { [] },
                  parent_trace_id:         row[:parent_id],
                  child_trace_ids:         parse_db_json(row[:child_ids], 'child_ids') { [] },
                  unresolved:              row[:unresolved] || false,
                  consolidation_candidate: row[:consolidation_candidate] || false
                }
              end

              def parse_db_content(raw)
                return raw unless raw.is_a?(String)

                stripped = raw.strip
                return raw unless parseable_content_json?(stripped)

                parsed = json_load(stripped)
                parsed.is_a?(Hash) || parsed.is_a?(Array) ? parsed : raw
              rescue Legion::JSON::ParseError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_trace_content)
                raw
              end

              def parseable_content_json?(value)
                return true if value.start_with?('{')
                return false unless value.start_with?('[')

                first_array_value = value[1..]&.lstrip
                return false if first_array_value.nil?

                return true if %w[{ [ " ]].include?(first_array_value[0])
                return true if first_array_value.match?(/\A-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?(?=\s*(?:,|\]))/)

                %w[true false null].any? { |literal| first_array_value.match?(/\A#{literal}(?=\s*(?:,|\]))/) }
              end

              def deserialize_emotional_valence(raw)
                return 0.0 if raw.nil? || raw.to_s.strip.empty?

                Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.normalize_emotional_valence(raw)
              end

              def parse_db_json(raw, field, symbolize: false, &default)
                return default&.call if raw.nil? || raw.to_s.strip.empty?

                parsed = json_load(raw.to_s)
                symbolize ? symbolize_keys(parsed) : parsed
              rescue Legion::JSON::ParseError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_trace_metadata, field: field)
                default&.call
              end

              def symbolize_keys(value)
                case value
                when Hash
                  value.each_with_object({}) do |(key, nested), memo|
                    memo[key.to_sym] = symbolize_keys(nested)
                  end
                when Array
                  value.map { |nested| symbolize_keys(nested) }
                else
                  value
                end
              end

              def apply_link(traces:, associations:, pair:, count:, policy:)
                a, b = pair
                return unless traces.key?(id: a) && traces.key?(id: b)

                [pair, [b, a]].each do |source, target|
                  associations[source] = associations.fetch(source, {}).merge(target => count).freeze
                  next if count < policy[:coactivation_threshold]

                  trace = traces.fetch(id: source)
                  links = trace[:associated_traces]
                  next if links.include?(target) || links.size >= policy[:max_associations]

                  traces[source] = trace.revised(fields: { associated_traces: links + [target] })
                end
              end
            end
          end
        end
      end
    end
  end
end
