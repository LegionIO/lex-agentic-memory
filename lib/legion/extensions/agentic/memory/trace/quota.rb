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

            def enforce!(store, **)
              evict_count = store.count - max_traces
              evict!(store, evict_count) if evict_count.positive?

              return unless store.respond_to?(:total_bytes)

              overage = store.total_bytes - max_bytes
              evict!(store, estimate_eviction_count(overage)) if overage.positive?
            end

            def within_limits?(store, **)
              return store.count <= max_traces unless store.respond_to?(:total_bytes)

              store.count <= max_traces && store.total_bytes <= max_bytes
            end

            private

            def evict!(store, count)
              return if count <= 0

              case eviction
              when :lru
                store.delete_least_recently_used(count: count)
              when :lowest_confidence
                store.delete_lowest_confidence(count: count)
              end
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
