# frozen_string_literal: true

require 'legion/extensions/agentic/memory/settings'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          class Quota
            attr_reader :max_traces, :max_bytes, :eviction

            def initialize(max_traces: Legion::Extensions::Agentic::Memory.settings[:quota][:max_traces],
                           max_bytes: Legion::Extensions::Agentic::Memory.settings[:quota][:max_bytes],
                           eviction: Legion::Extensions::Agentic::Memory.settings[:quota][:eviction], **)
              Legion::Extensions::Agentic::Memory::Validation.quota!(quota: { max_traces: max_traces, max_bytes: max_bytes, eviction: eviction })
              @max_traces = max_traces
              @max_bytes = max_bytes
              @eviction = eviction.to_sym
            end

            # Rank the store snapshot before deleting anything. The same
            # ordering applies to scheduled, explicit and type-limited calls.
            def self.candidates(traces:, count:, eviction:, trace_type: nil, **)
              return [] unless count.is_a?(Integer) && count.positive?

              eligible = traces.reject { |trace| trace[:trace_type].to_s == 'firmware' || trace[:unresolved] }
              eligible.select! { |trace| trace[:trace_type].to_s == trace_type.to_s } if trace_type
              field, fallback = eviction == :lru ? [:last_reinforced, Time.at(0)] : [:confidence, 0.0]
              eligible.min_by(count) { |trace| [trace[field] || fallback, trace[:trace_id]] }
            end

            # Legacy traces can predate the unresolved flag. Only resolved
            # records are eligible for eviction, regardless of their rank.
            def self.evictable_rows(rows:, **)
              rows.exclude(trace_type: 'firmware').where(Sequel.|({ unresolved: false }, { unresolved: nil }))
            end

            # Charge the exact bytes reclaimed by count eviction before
            # requesting any more candidates. A zero-byte row cannot help the
            # second pass. Both passes share the caller's single batch limit.
            def eviction_ids(count:, bytes:, limit:, **)
              removed = []
              excess = bytes - max_bytes
              required = [count - max_traces, limit].min
              if required.positive?
                yield(limit: required, positive_only: false, skip: []).each do |id, size|
                  removed << id
                  excess -= size
                end
              end
              return removed unless excess.positive? && removed.size < limit

              yield(limit: limit - removed.size, positive_only: true, skip: removed).each do |id, size|
                removed << id
                excess -= size
                break unless excess.positive?
              end
              removed
            end

            # Keep positional stores for existing direct callers. Runners pass
            # a keyword store and bound the scheduled count and byte work together.
            def enforce!(legacy_store = nil, store: legacy_store, limit: nil, **)
              # The local adapter can rank individual stored sizes without
              # estimating the number of rows from a configured density.
              return store.stage_quota!(quota: self, limit: limit) if store.respond_to?(:stage_quota!)

              count = [trace_count(store) - max_traces, 0].max
              removed = evict!(store, limit ? [count, limit].min : count)
              return removed if limit && removed >= limit
              # Byte accounting is optional for caller-supplied store adapters.
              return removed unless store.respond_to?(:total_bytes)

              overage = store.total_bytes - max_bytes
              return removed unless overage.positive?

              estimate = estimate_eviction_count(overage)
              removed + evict!(store, limit ? [estimate, limit - removed].min : estimate)
            end

            def within_limits?(legacy_store = nil, store: legacy_store, **)
              return false if trace_count(store) > max_traces

              !store.respond_to?(:total_bytes) || store.total_bytes <= max_bytes
            end

            private

            # Caller-supplied adapters can expose just count. A mixed memory
            # view and a write-through SQL store need stricter quota counts.
            def trace_count(store)
              store.respond_to?(:quota_count) ? store.quota_count : store.count
            end

            def evict!(store, count)
              return 0 unless count.positive?

              result = case eviction
                       when :lru then store.delete_least_recently_used(count: count)
                       when :lowest_confidence then store.delete_lowest_confidence(count: count)
                       end
              # The legacy persistent store returns a count instead of IDs.
              result.is_a?(Array) ? result.size : result.to_i
            end

            def estimate_eviction_count(overage_bytes)
              density = Legion::Extensions::Agentic::Memory.settings[:quota][:estimated_traces_per_kib]
              Legion::Extensions::Agentic::Memory::Validation.integer!(value: density, name: 'quota.estimated_traces_per_kib')
              (overage_bytes / 1024.0 * density).ceil
            end
          end
        end
      end
    end
  end
end
