# lex-agentic-memory

Memory storage, retrieval and consolidation under `Legion::Extensions::Agentic::Memory`. See `README.md` for the current settings and the gemspec for dependencies.

## Sub-Modules

| Sub-Module | Purpose | Runner Methods |
|---|---|---|
| `Memory::PartnerKnowledge` | Scoped partner evidence and corrections | `observe`, `feedback` |
| `Memory::WorkRepository` | Scoped reservations and revision-checked completion | `prepare_next`, `reserve_work`, `finish_work` |
| `Memory::Trace` | Memory trace storage, power-law decay, Hebbian association, tiered retrieval | `store_trace`, `trace`, `retrieve_by_domain`, `reinforce`, `decay_cycle`, `enforce_quota`, `migrate_tier` |
| `Memory::Episodic` | Baddeley & Hitch episodic buffer — integrates working memory channels | `update_episodic_buffer`, `retrieve_episode` |
| `Memory::Semantic` | Long-term conceptual knowledge — spreading activation | `update_semantic_memory`, `retrieve_concept` |
| `Memory::SemanticPriming` | Prior exposure boosts retrieval speed for related concepts | `prime`, `decay`, `priming_status` |
| `Memory::SemanticSatiation` | Repeated activation reduces salience — cognitive desensitization | `saturate`, `recover`, `satiation_status` |
| `Memory::SourceMonitoring` | Attribution of memories to origin source | `update_source_monitoring`, `attribute_source` |
| `Memory::Transfer` | Knowledge transfer between domains | `transfer_learning` |
| `Memory::Archaeology` | Excavates dormant or deeply buried traces | `decay_all`, `excavate` |
| `Memory::Paleontology` | Excavating old knowledge layers | `cognitive_paleontology` |
| `Memory::Palimpsest` | Layered memory overwriting — recovering original layers | `decay_all_ghosts`, `write_layer` |
| `Memory::Compression` | Memory compression for storage efficiency | `compress_all`, `decompress` |
| `Memory::Hologram` | Distributed memory storage with holographic properties | `cognitive_hologram` |
| `Memory::Offloading` | Externalizing memory to reduce cognitive load | `cognitive_offloading` |
| `Memory::Nostalgia` | Nostalgic retrieval bias — past warmth enhancement | `age_memories`, `recall`, `analysis` |
| `Memory::Echo` | Echo/resonance of past experiences | `decay_all`, `echo_status` |
| `Memory::EchoChamber` | Self-reinforcing memory patterns | `decay_all`, `echo_chamber_status` |
| `Memory::ImmuneMemory` | Immune-style memory for threat patterns | `decay_all`, `cognitive_immune_memory` |
| `Memory::Reserve` | Cognitive reserve capacity | `update_cognitive_reserve`, `reserve_status` |
| `Memory::CommunicationPattern` | Tracks temporal and channel communication patterns across traces | `update_patterns`, `analyze_patterns`, `pattern_stats` |
| `Memory::Diary` | Per-agent chronological session diary — isolated memory wings | `write_diary`, `read_diary`, `search_diary`, `diary_stats` |

## Singleton Store Pattern

Public runners default to `Legion::Extensions::Agentic::Memory::Trace.shared_store`. Private operations require an authenticated owner and a matching local partition. Use `Legion::Extensions::Agentic::Memory::Trace.reset_store!` for test isolation.

## Actors

All actors extend `Legion::Extensions::Actors::Every` (interval-based).

| Actor | Interval | Target Method |
|---|---|---|
| `Memory::Archaeology::Actor::Decay` | 120s | `CognitiveArchaeology#decay_all` |
| `Memory::Compression::Actor::Maintenance` | 300s | `CognitiveCompression#compress_all` |
| `Memory::Echo::Actor::Decay` | 60s | `CognitiveEcho#decay_all` |
| `Memory::EchoChamber::Actor::Decay` | 60s | `CognitiveEchoChamber#decay_all` |
| `Memory::Episodic::Actor::Decay` | 15s | `EpisodicBuffer#update_episodic_buffer` |
| `Memory::ImmuneMemory::Actor::Decay` | 60s | `CognitiveImmuneMemory#decay_all` |
| `Memory::Nostalgia::Actor::Maintenance` | 120s | `Recall#age_memories` |
| `Memory::Palimpsest::Actor::Decay` | 60s | `CognitivePalimpsest#decay_all_ghosts` |
| `Memory::Reserve::Actor::Maintenance` | 60s | `CognitiveReserve#update_cognitive_reserve` |
| `Memory::Semantic::Actor::Decay` | 300s | `SemanticMemory#update_semantic_memory` |
| `Memory::SemanticPriming::Actor::Decay` | 30s | `SemanticPriming#decay` |
| `Memory::SemanticSatiation::Actor::Recovery` | 60s | `SemanticSatiation#recover` |
| `Memory::SourceMonitoring::Actor::Decay` | 60s | `SourceMonitoring#update_source_monitoring` |
| `Memory::Trace::Actor::Decay` | 60s | `Consolidation#decay_cycle` |
| `Memory::Trace::Actor::Quota` | 300s | `Consolidation#enforce_quota` |
| `Memory::Trace::Actor::TierMigration` | 300s | `Consolidation#migrate_tier` |

## Notes

- `Memory::Trace` incorporates the former `lex-memory` extension. This gem also defines `Memory::CommunicationPattern` and `Memory::Diary`.
- Trace migrations live under `trace/local_migrations/` and include partition-scoped associations.

## Tick Integration

- `memory_retrieval` uses `retrieve_and_reinforce`. The background actors own decay, tier migration and scheduled quota enforcement.
- A scheduled quota pass handles one configured batch. Check both `success` and `within_limits`. Quota eviction preserves firmware and unresolved evidence.
