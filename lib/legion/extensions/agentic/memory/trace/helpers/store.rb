# frozen_string_literal: true

require 'time'
require 'legion/logging'
require 'legion/json'
require 'legion/extensions/agentic/memory/settings'
require 'legion/extensions/agentic/memory/trace/storage_error'
require 'legion/extensions/agentic/memory/trace/helpers/local_persistence'
require 'legion/extensions/agentic/memory/trace/helpers/trace_scope'
require 'legion/extensions/agentic/memory/trace/helpers/maintenance'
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
              include Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence

              include Legion::Extensions::Agentic::Memory::Trace::Helpers::Maintenance

              attr_reader :traces, :associations, :partition_id, :identity

              def initialize(partition_id: nil, identity: nil, selection: {}, **)
                @mutex = Mutex.new
                @traces = {}
                @associations = Hash.new { |h, k| h[k] = Hash.new(0) }
                partition_id = Legion::Extensions::Agentic::Memory.settings[:agent_id] if partition_id.nil?
                @scope = Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.new(agent_id: partition_id, identity: identity)
                raise ArgumentError, 'invalid private trace scope' if identity && !@scope.valid?

                @partition_id = @scope.agent_id
                @identity = @scope.identity
                @selection = selection
                @dirty_trace_ids = Set.new
                @deleted_trace_ids = Set.new
                @quota_delete_ids = Set.new
                @pending_links = Hash.new(0)
                @persisted_trace_rows = {}
                load_from_local
              end

              def write_trace(trace:, **)
                return if Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.operational_trace?(trace: trace)

                persisted_trace = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.normalize_trace_affect(trace)
                persisted_trace[:partition_id] ||= @partition_id
                raise ArgumentError, 'mismatched trace owner' unless @scope.permits?(tags: persisted_trace[:domain_tags])
                raise ArgumentError, 'mismatched trace partition' if (@identity || @local_db) && persisted_trace[:partition_id].to_s != @partition_id

                @mutex.synchronize do
                  @deleted_trace_ids.delete(persisted_trace[:trace_id])
                  @quota_delete_ids.delete(persisted_trace[:trace_id])
                  @dirty_trace_ids << persisted_trace[:trace_id]
                  @traces[persisted_trace[:trace_id]] = persisted_trace
                end
                persisted_trace[:trace_id]
              end

              def trace(trace_id:, **)
                @mutex.synchronize { @traces[trace_id] }
              end

              def delete_trace(trace_id:, **)
                delete_many(trace_ids: [trace_id])
              end

              def delete_many(trace_ids:, **)
                @mutex.synchronize do
                  ids = trace_ids.select { |id| @traces.key?(id) }.to_set
                  next 0 if ids.empty?

                  @deleted_trace_ids.merge(ids.select { |id| @persisted_trace_rows.key?(id) })
                  remove_traces!(ids: ids)
                  ids.size
                end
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
                snapshot = @mutex.synchronize { @traces.values }
                snapshot.select { |t| t[:trace_type] == type && t[:strength] >= min_strength }
                        .sort_by { |t| -t[:strength] }
                        .first(limit)
              end

              def traces_by_domain(domain_tag:,
                                   min_strength: Legion::Extensions::Agentic::Memory.settings[:trace_query][:filter_min_strength],
                                   limit: Legion::Extensions::Agentic::Memory.settings[:trace_query][:domain_limit], **)
                snapshot = @mutex.synchronize { @traces.values }
                matches = snapshot.select { |t| t[:domain_tags].include?(domain_tag) && t[:strength] >= min_strength }
                                  .sort_by { |t| -t[:strength] }
                limit ? matches.first(limit) : matches
              end

              def associated_traces(trace_id:,
                                    min_strength: Legion::Extensions::Agentic::Memory.settings[:trace_query][:filter_min_strength],
                                    limit: Legion::Extensions::Agentic::Memory.settings[:trace_query][:association_limit],
                                    **)
                associated = @mutex.synchronize do
                  trace = @traces[trace_id]
                  next [] unless trace

                  trace[:associated_traces].filter_map { |id| @traces[id]&.dup }
                end

                associated
                  .select { |t| t[:strength] >= min_strength }
                  .sort_by { |t| -t[:strength] }
                  .first(limit)
              end

              def record_coactivation!(trace_id_a:, trace_id_b:, **)
                return if trace_id_a == trace_id_b

                policy = Legion::Extensions::Agentic::Memory.settings[:trace]

                Legion::Extensions::Agentic::Memory::Validation.trace!(trace: policy)

                @mutex.synchronize do
                  next false unless @traces.key?(trace_id_a) && @traces.key?(trace_id_b)

                  @associations[trace_id_a][trace_id_b] += 1
                  @associations[trace_id_b][trace_id_a] += 1
                  @pending_links[[trace_id_a, trace_id_b].sort] += 1

                  threshold = policy[:coactivation_threshold]
                  link_traces(id_a: trace_id_a, id_b: trace_id_b, max: policy[:max_associations]) if @associations[trace_id_a][trace_id_b] >= threshold
                  true
                end
              end

              def all_traces(min_strength: 0.0, **)
                snapshot = @mutex.synchronize { @traces.values }
                snapshot.select { |t| t[:strength] >= min_strength }
              end

              def count(**)
                @mutex.synchronize { @traces.size }
              end

              def quota_count(**)
                @mutex.synchronize { quota_traces.size }
              end

              def total_bytes(**)
                @mutex.synchronize { quota_traces.sum { |trace| content_bytes(trace) } }
              end

              def synchronize(**, &) = @mutex.synchronize(&)

              def firmware_traces(**)
                traces_by_type(type: :firmware)
              end

              def flush(**)
                save_to_local
              end

              # Legacy snapshot callers supply their array positionally.
              def restore_traces(traces, **) = restore_traces!(traces: traces)

              def restore_traces!(traces:, **)
                return false if @identity

                return false if Array(traces).any? { |trace| trace.is_a?(Hash) && !@scope.permits?(tags: trace[:domain_tags]) }

                snapshot = Array(traces).each_with_object({}) do |trace, memo|
                  next unless trace.is_a?(Hash) && trace[:trace_id]

                  return false if trace[:partition_id] && trace[:partition_id].to_s != @partition_id
                  return false if Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.operational_trace?(trace: trace)

                  restored = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.normalize_trace_affect(trace)
                  restored[:partition_id] ||= @partition_id
                  memo[restored[:trace_id]] = restored
                end

                @mutex.synchronize do
                  @deleted_trace_ids.merge(@persisted_trace_rows.keys - snapshot.keys)
                  @deleted_trace_ids.subtract(snapshot.keys)
                  @quota_delete_ids.clear
                  @traces = snapshot
                  @associations = Hash.new { |h, k| h[k] = Hash.new(0) }
                  @dirty_trace_ids = Set.new(@traces.keys)
                  @pending_links.clear
                end
                @local_db ? flush : true
              end

              def walk_associations(start_id:, max_hops: nil, min_strength: nil, **)
                query = Legion::Extensions::Agentic::Memory.settings[:trace_query]
                Legion::Extensions::Agentic::Memory::Validation.trace_query!(trace_query: query)
                max_hops = query[:max_hops] if max_hops.nil?
                min_strength = query[:min_strength] if min_strength.nil?
                return [] unless max_hops.positive?

                snapshot = @mutex.synchronize { @traces.dup }
                return [] unless snapshot.key?(start_id)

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

              def quota_traces
                @traces.values.select { |trace| trace[:partition_id].to_s == @partition_id }
              end

              def delete_ranked(count:, trace_type:, eviction:)
                @mutex.synchronize do
                  victims = Legion::Extensions::Agentic::Memory::Trace::Quota.candidates(
                    traces: quota_traces, count: count, eviction: eviction, trace_type: trace_type
                  )
                  stage_evictions(ids: victims.map { |trace| trace[:trace_id] })
                end
              end

              def stage_evictions(ids:)
                persisted = ids.select { |id| @persisted_trace_rows.key?(id) }
                @deleted_trace_ids.merge(persisted)
                @quota_delete_ids.merge(persisted)
                remove_traces!(ids: ids.to_set) unless ids.empty?
                ids
              end

              def remove_traces!(ids:)
                @dirty_trace_ids.subtract(ids)
                ids.each do |id|
                  @traces.delete(id)
                  @associations.delete(id)
                end
                @traces.each_value do |trace|
                  Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.detach_references!(trace: trace, ids: ids)
                end
                @associations.each_value { |links| links.delete_if { |id, _| ids.include?(id) } }
                @pending_links.delete_if { |(a, b), _| ids.include?(a) || ids.include?(b) }
              end

              # Sequel's SQLite default writes offsetless wall-clock values. Keep
              # the instant stable when the reader uses a different local zone.
              def serialize_timestamp(value)
                value.is_a?(Time) ? value.getutc.iso8601(6) : value
              end

              def content_bytes(trace)
                id = trace[:trace_id]
                stored = @persisted_trace_rows[id] unless @dirty_trace_ids.include?(id)
                stored ? stored.fetch(:content).bytesize : serialized_content(trace).bytesize
              end

              def serialized_content(trace)
                payload = trace.fetch(:content_payload) { trace[:content] }
                content = payload.is_a?(Hash) || payload.is_a?(Array) ? Legion::JSON.dump(payload) : payload.to_s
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
                  domain_tags:             trace[:domain_tags].is_a?(Array) ? Legion::JSON.dump(trace[:domain_tags]) : nil,
                  origin:                  trace[:origin].to_s,
                  created_at:              serialize_timestamp(trace[:created_at]),
                  last_reinforced:         serialize_timestamp(trace[:last_reinforced]),
                  last_decayed:            serialize_timestamp(trace[:last_decayed]),
                  reinforcement_count:     trace[:reinforcement_count],
                  confidence:              trace[:confidence],
                  storage_tier:            trace[:storage_tier].to_s,
                  partition_id:            trace[:partition_id],
                  associated_traces:       trace[:associated_traces].is_a?(Array) ? Legion::JSON.dump(trace[:associated_traces]) : nil,
                  parent_id:               trace[:parent_trace_id] || trace[:parent_id],
                  child_ids:               (trace[:child_trace_ids] || trace[:child_ids]).then do |v|
                                             v.is_a?(Array) ? Legion::JSON.dump(v) : nil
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
                  emotional_intensity:     row[:emotional_intensity],
                  domain_tags:             parse_db_json(row[:domain_tags], 'domain_tags') { [] },
                  origin:                  row[:origin]&.to_sym,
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

                parsed = Legion::JSON.load(stripped)
                parsed.is_a?(Hash) || parsed.is_a?(Array) ? parsed : raw
              rescue Legion::JSON::ParseError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_trace_content)
                raw
              end

              def parseable_content_json?(value)
                return true if value.start_with?('{')
                return false unless value.start_with?('[')

                first_array_value = value[1..]&.lstrip&.[](0)
                %w[{ [ " ]].include?(first_array_value)
              end

              def deserialize_emotional_valence(raw)
                return 0.0 if raw.nil? || raw.to_s.strip.empty?

                Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.normalize_emotional_valence(raw)
              end

              def parse_db_json(raw, field, symbolize: false, &default)
                return default&.call if raw.nil? || raw.to_s.strip.empty?

                parsed = Legion::JSON.load(raw.to_s)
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

              def link_traces(id_a:, id_b:, max:)
                trace_a = @traces[id_a]
                trace_b = @traces[id_b]
                return unless trace_a && trace_b

                changed = false

                unless trace_a[:associated_traces].include?(id_b) || trace_a[:associated_traces].size >= max
                  trace_a[:associated_traces] << id_b
                  changed = true
                end

                unless trace_b[:associated_traces].include?(id_a) || trace_b[:associated_traces].size >= max
                  trace_b[:associated_traces] << id_a
                  changed = true
                end

                changed
              end
            end
          end
        end
      end
    end
  end
end
