# frozen_string_literal: true

require 'legion/settings'
require 'legion/settings/deep_merge'
require 'legion/extensions/agentic/memory/helpers/legacy_settings'

module Legion
  module Extensions
    module Agentic
      module Memory
        extend Legion::Settings::Helper

        def self.default_settings(**)
          defaults = {
            agent_id:          'default',
            tenant_id:         nil,
            trace_store:       :local,
            pre_compact:       { enabled: true },
            snapshot:          {
              enabled:               false,
              directory:             '~/.legionio/snapshots',
              auto_restore_on_boot:  true,
              auto_save_on_shutdown: true,
              max_count:             10
            },
            partner_knowledge: {
              direct_threshold: 0.8, support_threshold: 0.7, support_count: 2,
              max_entries: 48, max_evidence: 6, max_episodes: 24, inference_window: 128,
              recall_limit: 3, hypothesis_limit: 1, recent_limit: 5,
              topic_relevance: 0.95, cue_relevance: 0.8
            },
            work_repository:   { max_pending_scan: 8 },
            quota:             { max_traces: 10_000, max_bytes: 52_428_800, eviction: :lru },
            batch_decay:       { rate: 0.999, min_confidence: 0.01, interval_hours: 1 },
            error_tracer:      { debounce_window: 60, cleanup_threshold: 500 },
            trace_query:       {
              type_limit: 100, domain_limit: 100, sql_domain_limit: 50,
              association_limit: 20, reinforcement_limit: 10,
              max_hops: 12, min_strength: 0.1
            },
            trace:             {
              local_batch_size:       400,
              cache_batch_size:       500,
              cache_ttl:              86_400,
              hot_ttl:                86_400,
              max_associations:       20,
              coactivation_threshold: 3,
              tick_interval:          60,
              hot_tier_window:        86_400,
              warm_tier_window:       7_776_000,
              retrieval_recency_half: 3600,
              prune_threshold:        0.01,
              association_bonus:      0.15,
              emotional_weight:       0.3,
              reinforcement_amount:   0.1,
              imprint_multiplier:     3.0
            }
          }
          # The host fills missing keys from these defaults. Never write through
          # to the operator's settings or replace an explicit nested value.
          legacy = Legion::Extensions::Agentic::Memory::Helpers::LegacySettings.values
          Legion::Settings::DeepMerge.merge_defaults(defaults: defaults, settings: legacy)
        end
      end
    end
  end
end
