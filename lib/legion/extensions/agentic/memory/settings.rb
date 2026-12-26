# frozen_string_literal: true

require 'legion/settings'
require 'legion/extensions/agentic/memory/validation'

module Legion
  module Extensions
    module Agentic
      module Memory
        extend Legion::Settings::Helper

        def self.default_settings(**)
          {
            agent_id:          'default',
            tenant_id:         nil,
            trace_store:       :local,
            interval_seconds:  {
              archaeology: 120, compression: 300, echo: 60, echo_chamber: 60, episodic: 15,
              immune_memory: 60, nostalgia: 120, palimpsest: 60, reserve: 60, semantic: 300,
              semantic_priming: 30, semantic_satiation: 60, source_monitoring: 60
            },
            pre_compact:       { enabled: true },
            diary:             { default_limit: 20, max_limit: 200, max_content_size: 65_536 },
            persistent_store:  { default_limit: 50, default_confidence: 1.0, min_confidence: 0.0 },
            snapshot:          {
              enabled: false, directory: '~/.legionio/snapshots', max_count: 10,
              auto_restore_on_boot: true, auto_save_on_shutdown: true
            },
            partner_knowledge: {
              direct_threshold: 0.8, support_threshold: 0.7, support_count: 2,
              max_entries: 48, max_evidence: 6, max_episodes: 24, inference_window: 128,
              recall_limit: 3, hypothesis_limit: 1, recent_limit: 5,
              topic_relevance: 0.95, cue_relevance: 0.8
            },
            work_repository:   { max_pending_scan: 8 },
            dream_window:      { history_limit: 256, recent_limit: 64, association_limit: 80, agenda_page_size: 64 },
            quota:             {
              max_traces: 10_000, max_bytes: 52_428_800, eviction: :lru, estimated_traces_per_kib: 10,
              interval_seconds: 300, initial_delay_seconds: 15, ranking_page_size: 5000
            },
            batch_decay:       { rate: 0.999, min_confidence: 0.01, interval_hours: 1 },
            error_tracer:      {
              debounce_window: 60, cleanup_threshold: 500, debounce_prefix_length: 101, shutdown_timeout: 5,
              confidence: 0.9, error_valence: -0.6, error_intensity: 0.7, fatal_valence: -0.8, fatal_intensity: 0.9
            },
            trace_query:       {
              type_limit: 100, domain_limit: 100, sql_domain_limit: 50,
              association_limit: 20, reinforcement_limit: 10, contact_sample_limit: 32,
              max_hops: 12, min_strength: 0.1, filter_min_strength: 0.0
            },
            trace:             {
              starting_strengths:      { identity: 1.0, procedural: 0.4, trust: 0.3, semantic: 0.5, episodic: 0.6, sensory: 0.4 },
              base_decay_rates:        { identity: 0.001, procedural: 0.005, trust: 0.008, semantic: 0.01, episodic: 0.02, sensory: 0.1 },
              default_confidence: 0.5, tick_interval: 60, tier_migration_interval: 300,
              local_batch_size: 400, cache_batch_size: 500,
              cache_ttl: 86_400, hot_ttl: 86_400,
              max_associations: 20, coactivation_threshold: 3,
              hot_tier_window: 86_400, warm_tier_window: 7_776_000,
              retrieval_recency_half: 3600, prune_threshold: 0.01, association_bonus: 0.15,
              emotional_weight: 0.3, reinforcement_amount: 0.1, imprint_multiplier: 3.0
            }
          }
        end
      end
    end
  end
end

# Direct clients and event hooks can run before extension discovery. The
# loader preserves operator values and replays these defaults on reload.
Legion::Settings.get.load_module_settings(
  extensions: { agentic: { memory: Legion::Extensions::Agentic::Memory.default_settings } }
)
