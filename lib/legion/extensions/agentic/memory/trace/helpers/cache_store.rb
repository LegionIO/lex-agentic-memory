# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/helpers/trace_scope'
require 'legion/extensions/agentic/memory/trace/quota'
require 'legion/extensions/agentic/memory/trace/helpers/store_compatibility'
require 'legion/logging'
require 'legion/json'
require 'legion/cache'
require 'legion/extensions/agentic/memory/trace/helpers/trace'
require 'legion/extensions/agentic/memory/trace/storage_error'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            # Cache-backed store using Legion::Cache (Memcached/Redis).
            # Each trace is stored as an individual cache key for scalability.
            # An index key tracks all known trace IDs.
            # Keeps a local in-memory copy for fast reads; syncs to cache on flush.
            class CacheStore
              include Legion::Extensions::Agentic::Memory::Trace::Helpers::StoreCompatibility
              include Legion::Logging::Helper
              include Legion::Cache::Helper

              attr_reader :traces, :associations, :partition_id

              def initialize(partition_id: nil, **)
                log.info('[memory] CacheStore initialized (memcached-backed, per-key)')
                @mutex        = Mutex.new
                @traces       = {}
                @associations = {}
                @dirty_ids    = Set.new
                @deleted_ids  = Set.new
                @legacy_fault_ids = Set.new
                @assoc_dirty  = false
                @partition_id = (partition_id || Legion::Extensions::Agentic::Memory.settings[:agent_id]).to_s.dup.freeze
                # Global legacy cache keys cannot establish agent ownership and must not be hydrated.
                @cache_prefix = "legion:memory:partition:#{@partition_id}:"
                load_index
                log.info("[memory] CacheStore loaded #{@traces.size} traces from cache")
              end

              def write_trace(trace:, **)
                return unless Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.public_trace?(trace: trace)

                normalized_trace = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.normalize_trace_affect(trace)
                normalized_trace[:partition_id] ||= @partition_id
                return unless normalized_trace[:partition_id].to_s == @partition_id

                @mutex.synchronize do
                  return if @legacy_fault_ids.include?(normalized_trace[:trace_id])

                  @deleted_ids.delete(normalized_trace[:trace_id])
                  @traces[normalized_trace[:trace_id]] = normalized_trace
                  @dirty_ids << normalized_trace[:trace_id]
                end
                normalized_trace[:trace_id]
              end

              def trace(trace_id:, **)
                @traces[trace_id]
              end

              def delete_trace(trace_id:, **)
                @mutex.synchronize do
                  return 0 if @legacy_fault_ids.include?(trace_id)

                  remove_traces!(ids: Set[trace_id])
                end
                1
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
                snapshot.select { |t| t[:domain_tags].include?(domain_tag) && t[:strength] >= min_strength }
                        .sort_by { |t| -t[:strength] }
                        .first(limit)
              end

              def associated_traces(trace_id:,
                                    min_strength: Legion::Extensions::Agentic::Memory.settings[:trace_query][:filter_min_strength],
                                    limit: Legion::Extensions::Agentic::Memory.settings[:trace_query][:association_limit],
                                    **)
                trace = @traces[trace_id]
                return [] unless trace

                trace[:associated_traces]
                  .filter_map { |id| @traces[id] }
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

                  @associations[trace_id_a] ||= {}
                  @associations[trace_id_b] ||= {}
                  @associations[trace_id_a][trace_id_b] = (@associations[trace_id_a][trace_id_b] || 0) + 1
                  @associations[trace_id_b][trace_id_a] = (@associations[trace_id_b][trace_id_a] || 0) + 1

                  threshold = policy[:coactivation_threshold]
                  if @associations[trace_id_a][trace_id_b] >= threshold && link_traces(id_a: trace_id_a, id_b: trace_id_b, max: policy[:max_associations])
                    @dirty_ids << trace_id_a
                    @dirty_ids << trace_id_b
                  end
                  @assoc_dirty = true
                end
              end

              def all_traces(min_strength: 0.0, **)
                snapshot = @mutex.synchronize { @traces.values }
                snapshot.select { |t| t[:strength] >= min_strength }
              end

              def count(**)
                @traces.size
              end

              def quota_count(**)
                @mutex.synchronize { @traces.size + @legacy_fault_ids.size }
              end

              def synchronize(**, &) = @mutex.synchronize(&)

              def firmware_traces(**)
                traces_by_type(type: :firmware)
              end

              def walk_associations(start_id:, max_hops: nil, min_strength: nil, **)
                query = Legion::Extensions::Agentic::Memory.settings[:trace_query]
                Legion::Extensions::Agentic::Memory::Validation.trace_query!(trace_query: query)
                max_hops = query[:max_hops] if max_hops.nil?
                min_strength = query[:min_strength] if min_strength.nil?
                return [] unless max_hops.positive?

                snapshot = @mutex.synchronize { @traces.dup }
                return [] unless snapshot.key?(start_id)

                results = []
                visited = Set.new([start_id])
                queue   = [[start_id, 0, [start_id]]]

                snapshot.size.times do
                  break if queue.empty?

                  current_id, depth, path = queue.shift
                  current = snapshot[current_id]
                  next unless current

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

              # Write dirty traces to cache as individual keys
              def flush(**)
                policy = Legion::Extensions::Agentic::Memory.settings[:trace]
                Legion::Extensions::Agentic::Memory::Validation.trace!(trace: policy)
                @mutex.synchronize do
                  flush_deleted
                  flush_traces(policy: policy)
                  flush_associations(ttl: policy[:cache_ttl])
                  flush_index(ttl: policy[:cache_ttl])
                  log.debug("[memory] CacheStore flushed #{@dirty_ids.size} dirty traces (#{@traces.size} total)")
                  @dirty_ids.clear
                  @deleted_ids.clear
                end
              end

              # Pull latest state from cache
              def reload(**)
                @traces.clear
                @legacy_fault_ids.clear
                @associations = {}
                @dirty_ids.clear
                @deleted_ids.clear
                @assoc_dirty = false
                load_index
                log.debug("[memory] CacheStore reloaded #{@traces.size} traces from cache")
              end

              private

              def trace_key(trace_id)
                "#{@cache_prefix}trace:#{trace_id}"
              end

              def cached_trace(id)
                trace = cache_get(trace_key(id))
                return unless trace.is_a?(Hash) && trace[:trace_id] == id
                return if trace[:partition_id] && trace[:partition_id].to_s != @partition_id
                return unless Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.public_tags?(tags: trace[:domain_tags])
                return trace unless Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.operational_trace?(trace: trace)

                @legacy_fault_ids << id
                nil
              end

              def load_index
                legacy_index = cache_get('legion:memory:trace_index')
                if legacy_index.is_a?(Array) && !legacy_index.empty?
                  log.warn('[memory] Ignoring legacy global cache history: agent ownership is ambiguous; legacy keys remain untouched')
                end

                index = cache_get("#{@cache_prefix}index")
                return unless index.is_a?(Array)

                loaded = 0
                index.each do |id|
                  trace = cached_trace(id)
                  next unless trace

                  @traces[id] = trace
                  loaded += 1
                end
                associations = cache_get("#{@cache_prefix}associations")
                if associations.is_a?(Hash)
                  @associations = associations.each_with_object({}) do |(id, links), restored|
                    next unless @traces.key?(id)

                    restored[id] = links.select { |target, _count| @traces.key?(target) }
                  end
                end
                log.debug("[memory] CacheStore loaded #{loaded}/#{index.size} traces from index")
              rescue IOError, SystemCallError, Legion::JSON::ParseError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_cache_read)
              end

              def delete_ranked(count:, trace_type:, eviction:)
                @mutex.synchronize do
                  victims = Legion::Extensions::Agentic::Memory::Trace::Quota.candidates(
                    traces: @traces.values, count: count, eviction: eviction, trace_type: trace_type
                  )
                  ids = victims.map { |trace| trace[:trace_id] }
                  remove_traces!(ids: ids.to_set) unless ids.empty?
                  ids
                end
              end

              # Clean surviving links in one pass for the whole batch.
              def remove_traces!(ids:)
                ids.each do |id|
                  @traces.delete(id)
                  @associations.delete(id)
                end
                @traces.each_value do |trace|
                  changed = Legion::Extensions::Agentic::Memory::Trace::Helpers::Trace.detach_references!(trace: trace, ids: ids)
                  @dirty_ids << trace[:trace_id] if changed
                end
                @associations.each_value { |links| links.delete_if { |id, _| ids.include?(id) } }
                @dirty_ids.subtract(ids)
                @deleted_ids.merge(ids)
                @assoc_dirty = true
              end

              def flush_traces(policy:)
                return if @dirty_ids.empty?

                @dirty_ids.each_slice(policy[:cache_batch_size]) do |batch|
                  batch.each do |id|
                    trace = @traces[id]
                    next unless trace

                    raise IOError, 'memory cache trace write failed' unless cache_set(trace_key(id), trace, ttl: policy[:cache_ttl])
                  end
                end
              end

              def flush_deleted
                @deleted_ids.each do |id|
                  key = trace_key(id)
                  raise IOError, 'memory cache trace deletion failed' if !cache_delete(key) && cache_exist?(key)
                end
              end

              def flush_associations(ttl:)
                return unless @assoc_dirty

                saved = cache_set("#{@cache_prefix}associations", strip_default_procs(@associations), ttl: ttl)
                raise IOError, 'memory cache association write failed' unless saved

                @assoc_dirty = false
              end

              def flush_index(ttl:)
                return if @dirty_ids.empty? && @deleted_ids.empty?

                ids = @traces.keys + @legacy_fault_ids.to_a
                raise IOError, 'memory cache index write failed' unless cache_set("#{@cache_prefix}index", ids, ttl: ttl)
              end

              def strip_default_procs(hash)
                hash.each_with_object({}) do |(k, v), plain|
                  plain[k] = v.is_a?(Hash) ? {}.merge(v) : v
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
