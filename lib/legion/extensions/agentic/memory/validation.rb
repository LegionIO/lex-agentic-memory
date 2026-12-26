# frozen_string_literal: true

module Legion
  module Extensions
    module Agentic
      module Memory
        # Validate inputs without loading, merging or mutating settings.
        module Validation
          def self.storage!(agent_id:, tenant_id:, trace_store:, **)
            raise ArgumentError, 'memory.trace_store must be local or shared' unless %w[local shared].include?(trace_store.to_s)

            identifier!(value: agent_id, name: :agent_id)
            identifier!(value: tenant_id, name: :tenant_id) unless tenant_id.nil?
          end

          def self.identifier!(value:, name:, **)
            raise ArgumentError, "memory.#{name} must be an identifier" unless value.is_a?(String) || value.is_a?(Integer) || value.is_a?(Symbol)

            text = value.to_s
            return if text.bytesize.between?(1, 512) && text.valid_encoding? && (text.encoding == Encoding::UTF_8 || text.ascii_only?) &&
                      !text.strip.empty? && !text.include?("\0")

            raise ArgumentError, "memory.#{name} must be a nonblank identifier"
          end

          def self.lifecycle!(snapshot:, pre_compact:, **)
            raise ArgumentError, 'memory.snapshot must be a hash' unless snapshot.is_a?(Hash)
            raise ArgumentError, 'memory.pre_compact must be a hash' unless pre_compact.is_a?(Hash)

            flags = snapshot.values_at(:enabled, :auto_restore_on_boot, :auto_save_on_shutdown) + [pre_compact[:enabled]]
            raise ArgumentError, 'memory snapshot and pre_compact switches must be boolean' unless flags.all? { |flag| [true, false].include?(flag) }
            unless snapshot[:directory].is_a?(String) && !snapshot[:directory].strip.empty? && !snapshot[:directory].include?("\0")
              raise ArgumentError, 'memory.snapshot.directory must be a nonblank path'
            end

            integer!(value: snapshot[:max_count], name: 'snapshot.max_count')
          end

          def self.partner_knowledge!(partner_knowledge:, **)
            raise ArgumentError, 'memory.partner_knowledge must be a hash' unless partner_knowledge.is_a?(Hash)

            # The shared Language/Executive evidence contract sets the floor.
            number!(value: partner_knowledge[:direct_threshold], name: 'partner_knowledge.direct_threshold', range: 0.8..1)
            number!(value: partner_knowledge[:support_threshold], name: 'partner_knowledge.support_threshold', range: 0.7..1)
            { max_entries: 48, max_evidence: 6, max_episodes: 24, inference_window: 128,
              recall_limit: 8, hypothesis_limit: 8, recent_limit: 8 }.each do |key, maximum|
              integer!(value: partner_knowledge[key], name: "partner_knowledge.#{key}", range: 1..maximum)
            end
            raise ArgumentError, 'memory.partner_knowledge.max_evidence cannot be less than two' if partner_knowledge[:max_evidence] < 2

            integer!(value: partner_knowledge[:support_count], name: 'partner_knowledge.support_count', range: 2..partner_knowledge[:max_evidence])
            %i[topic_relevance cue_relevance].each do |key|
              number!(value: partner_knowledge[key], name: "partner_knowledge.#{key}", range: 0...1)
            end
            return unless partner_knowledge[:cue_relevance] > partner_knowledge[:topic_relevance]

            raise ArgumentError,
                  'memory.partner_knowledge.cue_relevance cannot exceed topic_relevance'
          end

          def self.work_repository!(work_repository:, **)
            raise ArgumentError, 'memory.work_repository must be a hash' unless work_repository.is_a?(Hash)

            integer!(value: work_repository[:max_pending_scan], name: 'work_repository.max_pending_scan', range: 1..8)
          end

          def self.quota!(quota:, **)
            raise ArgumentError, 'memory.quota must be a hash' unless quota.is_a?(Hash)

            integer!(value: quota[:max_traces], name: 'quota.max_traces')
            integer!(value: quota[:max_bytes], name: 'quota.max_bytes')
            raise ArgumentError, 'memory.quota.eviction must be lru or lowest_confidence' unless %w[lru lowest_confidence].include?(quota[:eviction].to_s)
          end

          def self.batch_decay!(batch_decay:, **)
            raise ArgumentError, 'memory.batch_decay must be a hash' unless batch_decay.is_a?(Hash)

            integer!(value: batch_decay[:interval_hours], name: 'batch_decay.interval_hours')
            %i[rate min_confidence].each { |key| number!(value: batch_decay[key], name: "batch_decay.#{key}", range: 0..1) }
          end

          def self.error_tracer!(error_tracer:, **)
            raise ArgumentError, 'memory.error_tracer must be a hash' unless error_tracer.is_a?(Hash)

            integer!(value: error_tracer[:debounce_window], name: 'error_tracer.debounce_window', range: 0..)
            %i[cleanup_threshold debounce_prefix_length shutdown_timeout].each do |key|
              integer!(value: error_tracer[key], name: "error_tracer.#{key}")
            end
            %i[error_valence fatal_valence].each { |key| number!(value: error_tracer[key], name: "error_tracer.#{key}", range: -1..1) }
            %i[error_intensity fatal_intensity confidence].each { |key| number!(value: error_tracer[key], name: "error_tracer.#{key}", range: 0..1) }
          end

          def self.trace_query!(trace_query:, **)
            raise ArgumentError, 'memory.trace_query must be a hash' unless trace_query.is_a?(Hash)

            %i[type_limit domain_limit sql_domain_limit association_limit reinforcement_limit max_hops].each do |key|
              integer!(value: trace_query[key], name: "trace_query.#{key}")
            end
            number!(value: trace_query[:min_strength], name: 'trace_query.min_strength', range: 0..1)
            number!(value: trace_query[:filter_min_strength], name: 'trace_query.filter_min_strength', range: 0..1)
          end

          # A scoped contact lookup and its receipt selector must accept the same window.
          def self.contact_sample!(limit:, **)
            integer!(value: limit, name: 'trace_query.contact_sample_limit', range: 1..400)
          end

          def self.dream_window!(window:, **)
            raise ArgumentError, 'memory.dream_window must be a hash' unless window.is_a?(Hash)

            %i[history_limit agenda_page_size].each do |key|
              integer!(value: window[key], name: "dream_window.#{key}", range: 1..400)
            end
            %i[recent_limit association_limit].each do |key|
              integer!(value: window[key], name: "dream_window.#{key}", range: 0..400)
            end
          end

          def self.trace!(trace:, **)
            raise ArgumentError, 'memory.trace must be a hash' unless trace.is_a?(Hash)

            { local_batch_size: 400, cache_batch_size: 500, max_associations: 20 }.each do |key, maximum|
              integer!(value: trace[key], name: "trace.#{key}", range: 1..maximum)
            end
            %i[cache_ttl hot_ttl coactivation_threshold tick_interval hot_tier_window warm_tier_window retrieval_recency_half].each do |key|
              integer!(value: trace[key], name: "trace.#{key}")
            end
            raise ArgumentError, 'memory.trace.warm_tier_window cannot be shorter than hot_tier_window' if trace[:warm_tier_window] < trace[:hot_tier_window]

            %i[prune_threshold association_bonus emotional_weight reinforcement_amount].each do |key|
              number!(value: trace[key], name: "trace.#{key}", range: 0..1)
            end
            number!(value: trace[:imprint_multiplier], name: 'trace.imprint_multiplier', range: 1..)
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
