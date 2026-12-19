# frozen_string_literal: true

require 'legion/extensions/agentic/memory/settings'
require 'legion/settings/helper'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Helpers
          # Resolve a fresh policy at the operation boundary. The host may have
          # installed defaults already, while a standalone client may have none.
          module Policy
            extend Legion::Settings::Helper

            def self.values(**)
              configured = settings
              raise ArgumentError, 'memory settings must be a hash' unless configured.is_a?(Hash)

              defaults = Legion::Extensions::Agentic::Memory.default_settings
              Legion::Settings::DeepMerge.merge_defaults(defaults: defaults, settings: configured)
            end

            def self.storage(**)
              config = values
              raise ArgumentError, 'memory.trace_store must be local or shared' unless %w[local shared].include?(config[:trace_store].to_s)

              {
                agent_id:    identifier(value: config[:agent_id], name: :agent_id),
                tenant_id:   config[:tenant_id].nil? ? nil : identifier(value: config[:tenant_id], name: :tenant_id),
                trace_store: config[:trace_store].to_sym
              }.freeze
            end

            def self.identifier(value:, name:, **)
              raise ArgumentError, "memory.#{name} must be an identifier" unless value.is_a?(String) || value.is_a?(Integer) || value.is_a?(Symbol)

              text = value.to_s
              unless text.bytesize.between?(1, 512) && text.valid_encoding? && (text.encoding == Encoding::UTF_8 || text.ascii_only?) &&
                     !text.strip.empty? && !text.include?("\0")
                raise ArgumentError, "memory.#{name} must be a nonblank identifier"
              end

              text.dup.freeze
            end

            def self.lifecycle(**)
              config = values
              snapshot = section(config: config, name: :snapshot)
              compact = section(config: config, name: :pre_compact)
              flags = snapshot.values_at(:enabled, :auto_restore_on_boot, :auto_save_on_shutdown) + [compact[:enabled]]
              if config.key?(:gaia)
                gaia = section(config: config, name: :gaia)
                flags << gaia[:enabled] if gaia.key?(:enabled)
                if gaia.key?(:learning)
                  learning = section(config: gaia, name: :learning)
                  flags << learning[:enabled] if learning.key?(:enabled)
                end
              end
              raise ArgumentError, 'memory snapshot, pre_compact and gaia switches must be boolean' unless flags.all? { |flag| [true, false].include?(flag) }
              unless snapshot[:directory].is_a?(String) && !snapshot[:directory].strip.empty? && !snapshot[:directory].include?("\0")
                raise ArgumentError, 'memory.snapshot.directory must be a nonblank path'
              end

              integer!(value: snapshot[:max_count], name: 'snapshot.max_count')
              config
            end

            def self.partner_knowledge(**)
              policy = section(config: values, name: :partner_knowledge)
              # The shared Language/Executive evidence contract sets the floor.
              number!(value: policy[:direct_threshold], name: 'partner_knowledge.direct_threshold', range: 0.8..1)
              number!(value: policy[:support_threshold], name: 'partner_knowledge.support_threshold', range: 0.7..1)
              { max_entries: 48, max_evidence: 6, max_episodes: 24, inference_window: 128,
                recall_limit: 8, hypothesis_limit: 8, recent_limit: 8 }.each do |key, maximum|
                integer!(value: policy[key], name: "partner_knowledge.#{key}", range: 1..maximum)
              end
              raise ArgumentError, 'memory.partner_knowledge.max_evidence cannot be less than two' if policy[:max_evidence] < 2

              integer!(value: policy[:support_count], name: 'partner_knowledge.support_count', range: 2..policy[:max_evidence])
              %i[topic_relevance cue_relevance].each do |key|
                number!(value: policy[key], name: "partner_knowledge.#{key}", range: 0...1)
              end
              raise ArgumentError, 'memory.partner_knowledge.cue_relevance cannot exceed topic_relevance' if policy[:cue_relevance] > policy[:topic_relevance]

              policy.freeze
            end

            def self.work_repository(**)
              policy = section(config: values, name: :work_repository)
              integer!(value: policy[:max_pending_scan], name: 'work_repository.max_pending_scan', range: 1..8)
              policy.freeze
            end

            def self.quota(**overrides)
              policy = section(config: values, name: :quota).merge(overrides.slice(:max_traces, :max_bytes, :eviction))
              integer!(value: policy[:max_traces], name: 'quota.max_traces')
              integer!(value: policy[:max_bytes], name: 'quota.max_bytes')
              raise ArgumentError, 'memory.quota.eviction must be lru or lowest_confidence' unless %w[lru lowest_confidence].include?(policy[:eviction].to_s)

              policy.freeze
            end

            def self.batch_decay(**overrides)
              policy = section(config: values, name: :batch_decay).merge(overrides.slice(:rate, :min_confidence))
              integer!(value: policy[:interval_hours], name: 'batch_decay.interval_hours')
              %i[rate min_confidence].each { |key| number!(value: policy[key], name: "batch_decay.#{key}", range: 0..1) }
              policy.freeze
            end

            def self.error_tracer(**)
              policy = section(config: values, name: :error_tracer)
              %i[debounce_window cleanup_threshold].each { |key| integer!(value: policy[key], name: "error_tracer.#{key}") }
              policy.freeze
            end

            def self.trace_query(**)
              policy = section(config: values, name: :trace_query)
              %i[type_limit domain_limit sql_domain_limit association_limit reinforcement_limit max_hops].each do |key|
                integer!(value: policy[key], name: "trace_query.#{key}")
              end
              number!(value: policy[:min_strength], name: 'trace_query.min_strength', range: 0..1)
              policy.freeze
            end

            # The runner forwards resolved values. Direct backend calls resolve
            # the same defaults once, without changing an explicit zero.
            def self.walk_limits(max_hops:, min_strength:, **)
              return [max_hops, min_strength] unless max_hops.nil? || min_strength.nil?

              policy = trace_query
              [max_hops.nil? ? policy[:max_hops] : max_hops, min_strength.nil? ? policy[:min_strength] : min_strength]
            end

            def self.trace(**)
              policy = section(config: values, name: :trace)
              { local_batch_size: 400, cache_batch_size: 500, max_associations: 20 }.each do |key, maximum|
                integer!(value: policy[key], name: "trace.#{key}", range: 1..maximum)
              end
              %i[cache_ttl hot_ttl coactivation_threshold tick_interval hot_tier_window warm_tier_window retrieval_recency_half].each do |key|
                integer!(value: policy[key], name: "trace.#{key}")
              end
              if policy[:warm_tier_window] < policy[:hot_tier_window]
                raise ArgumentError, 'memory.trace.warm_tier_window cannot be shorter than hot_tier_window'
              end

              %i[prune_threshold association_bonus emotional_weight reinforcement_amount].each do |key|
                number!(value: policy[key], name: "trace.#{key}", range: 0..1)
              end
              number!(value: policy[:imprint_multiplier], name: 'trace.imprint_multiplier', range: 1..)
              policy.freeze
            end

            def self.section(config:, name:, **)
              raise ArgumentError, "memory.#{name} must be a hash" unless config[name].is_a?(Hash)

              config[name]
            end

            def self.integer!(value:, name:, range: (1..), **)
              return if value.is_a?(Integer) && range.cover?(value)

              raise ArgumentError, "memory.#{name} must be an integer in #{range}"
            end

            def self.number!(value:, name:, range:, **)
              return if (value.is_a?(Integer) || value.is_a?(Float)) && value.finite? && range.cover?(value)

              raise ArgumentError, "memory.#{name} must be a finite number in #{range}"
            end
          end
        end
      end
    end
  end
end
