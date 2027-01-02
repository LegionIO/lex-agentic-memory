# Changelog

## [0.3.1] - 2027-01-01

### Changed
- Enable public trace snapshot lifecycle by default. Explicit `extensions.agentic.memory.snapshot.enabled: false` continues to disable snapshot binding, restore and shutdown checkpointing; bounded background maintenance and ordinary recall behavior are unchanged.

## [0.3.0] - 2027-01-01

### Changed
- **Breaking:** `Consolidation::Helpers::Extractor.extract` now requires `transcript:` as a keyword and accepts trailing caller context. Replace `Extractor.extract(transcript)` with `Extractor.extract(transcript: transcript)`; positional calls now raise `ArgumentError`.

## [0.2.30] - 2026-12-31

### Fixed
- Preserve scalar JSON array trace payloads through local SQLite cold reads while leaving bracketed operational text unparsed.
- Use the native JSON helper at the Trace Store persistence boundary.

## [0.2.29] - 2026-12-31

### Fixed
- Use the native logging helper and Legion JSON codec for communication-pattern persistence errors and payloads.
- Resolve internal Memory requires through gem-rooted paths while keeping standalone clients loadable.

## [0.2.28] - 2026-12-31

### Fixed
- Keep private-work selection and snapshot updates on the actual named local model without database handles or dataset helper arguments. Preserve the existing native work query for GAIA readers and publish a claim only after its revision-checked snapshot and scheduling update is acknowledged.
- Preserve acknowledged independent effects on a failed callback or concurrent revision. WorkRepository no longer starts or requires a transaction and does not claim rollback of other owners' writes.
- Require released `legion-data` 1.11.26 for the named local-model boundary and use published dependencies in development and CI.

## [0.2.27] - 2026-12-31

### Fixed
- Reserve snapshot lifecycle work under its state monitor while restoring and saving outside it. Preserve the exact pending boot through concurrent shutdown and failed acknowledgments without overwriting unreadable recovery state.

## [0.2.26] - 2026-12-31

### Fixed
- Keep the source agent out of tags sent to an explicitly supplied Apollo writer. Local compaction traces retain their source-agent identity.

## [0.2.25] - 2026-12-30

### Fixed
- Keep compaction durable in local Memory without an implicit Apollo publication. Log when no writer was supplied; preserve explicitly supplied project and technical writers.
- Keep original source ancestry and attribution in Memory instead of automatically enriching remote or later-promotable Apollo material.
- Use a bounded native local view for default compaction writes. Do not fall back to shared storage on local failure or load and flush another writer's backlog.
- Publish newly committed summary IDs to an already-open local reader in the same database and scope without replacing dirty or deleted cached records.
- Withhold saved counts and Apollo publication while a native outer transaction still owns an uncommitted flush.

## [0.2.24] - 2026-12-30

### Fixed
- Use Apollo's native global source context for derived classification, keeping rich message attribution on local paths and ordinary promotion text unchanged.

## [0.2.23] - 2026-12-30

### Fixed
- Preserve explicit schema-2 evidence ancestry through cold reads and count overlapping original sources once. Keep schema-1 writing as the default and reject unsupported downgrades.
- Retain original message attribution in derived compaction traces, reconcile stable session retries, and acknowledge saved summaries only after a successful local flush.
- Persist nullable source-agent identity through the existing local migration and trace codec. Keep legacy rows unknown.
- Compile SQLite against preview Ruby ABIs in development and CI while preserving stable-platform dependency selection.

## [0.2.22] - 2026-12-26

### Fixed
- Reject unacknowledged public cache flushes, sanitize quota failures, and exclude resolved logger stacks before shared SQL ranking and maintenance.
- Validate scoped input digests and receipt eligibility before applying contact limits. Commit warm and late SQLite records with one page checkpoint. Count protected memory-only slots for scheduling, not decay measurements.
- Use keyword lookups on the store index and name the diagnostic drain `flush!`. The coordinated legion-logging 1.5.23 producer supplies exception class and operation to native hooks. Older releases remain supported with fallback labels.

## [0.2.21] - 2026-12-24

### Fixed
- Preserve competing claims and their evidence when a requirement amendment changes only case, spacing or Unicode width in the work summary. Only an exact repeat of the wording and requirements keeps the amended fact ID unchanged.

## [0.2.20] - 2026-12-24

### Fixed
- Preserve other claims on the same topic when a correction changes only a requirement. Keep the original product when a repeated summary supplies unrelated documents and a different format or unrelated criteria without a correction.

## [0.2.19] - 2026-12-24

### Fixed
- Preserve required documents when a repeated assertion names only some of them, even if the spelling or source phrase changes. A partial passage request leaves the fact ID and evidence untouched. A reviewed correction can still narrow the list.

## [0.2.18] - 2026-12-24

### Added
- Remember a reviewed request to show an exact passage beside each checklist item. Keep existing fact IDs when the request is absent and reject incomplete source changes without recording support.

## [0.2.17] - 2026-12-24

### Fixed
- Apply the configured `partner_knowledge.direct_threshold` to source requirements even when no deliverable or review is requested. A source proposal below the threshold can no longer replace an established need or opportunity, create a new requirement or confirm a repeated one. The default stays at 0.8.

## [0.2.16] - 2026-12-24

### Added
- Let a caller of `PartnerKnowledge.observe` distinguish one confirmed, unchanged work amendment from rejected or stale input. The optional block receives only the current fact ID and adds no stored fields.

## [0.2.15] - 2026-12-24

### Fixed
- Keep a need or opportunity and its existing goal when a reviewed amendment repeats the exact text and leaves every requirement unchanged. A repeated amendment no longer restarts blocked work.

## [0.2.14] - 2026-12-24

### Fixed
- Leave a need or opportunity unchanged when a text-only correction repeats its exact value. Preserve its ID, evidence, sources, independent review and deliverable criteria without consuming the correction's evidence ID.

## [0.2.13] - 2026-12-24

### Added
- Keep a reviewed deliverable format and its criteria on the explicit need that requested them. The format survives restart alongside source and challenge requirements without changing standing preferences. Changing the format or criteria replaces the fact ID. Existing records keep their IDs.

## [0.2.12] - 2026-12-24

### Added
- Retain an explicitly requested independent challenge with the scoped need or opportunity. Keep the human claim separate from the evidence requirement. Changing either replaces the fact ID, and withdrawing the fact removes both. Existing work without a challenge keeps its ID.

### Changed
- Validate contact sampling and receipt selection against the same configured count. The existing 1 to 400 range remains independent of write batch size.

## [0.2.11] - 2026-12-24

### Fixed
- Preserve the original source order, evidence and fact ID when a repeat assertion only reorders or omits known document labels. A newly named source or an explicit correction still invalidates prior work.
- Protect claims awaiting a removal decision during fresh assertions, automatic expiry and capacity enforcement. Owner-confirmed forgetting frees only its specific target.

### Added
- Retain an explicit source requirement on the scoped need or opportunity that it qualifies. A replacement changes the fact ID, ordinary corroboration preserves the requirement, and forgetting the item removes it. Existing facts without a requirement keep their IDs.

## [0.2.10] - 2026-12-24

### Changed
- Read each component’s maintenance interval from its Memory settings. All 13 timers retain their previous defaults and reject nonpositive or noninteger intervals.

### Fixed
- Scheduled dreams now check their SQLite evidence again before committing, even when the full trace store is already open. An edited or removed source leaves the agenda and cursor unchanged. Committed additions and links appear in the shared store without flushing unrelated edits.

## [0.2.9] - 2026-12-23

### Fixed
- Preserve the stored JSON bytes of unchanged SQLite trace content and tags during reinforcement. A pending dream can still commit that evidence. Actual edits, concurrent writes and changes in ownership retain their existing checks.

## [0.2.8] - 2026-12-23

### Added
- Stagger the quota timer by 15 seconds at startup to reduce contention with tier migration and decay. Set `extensions.agentic.memory.quota.initial_delay_seconds` to zero to opt out. The normal 300-second interval and eviction rules are unchanged.
- Rank scheduled SQLite LRU candidates in smaller queries. Configure `extensions.agentic.memory.quota.ranking_page_size` from 1 to 10,000 physical IDs per query, with a default of 5,000.
- Expose the active public agent ID to local producers through `Trace.bound_agent_id`. It returns nil during shutdown and after a binding, configuration or database change until a valid host binding is available.
- Return `support_ids` on established inferred needs and opportunities so stricter goal policies can count only qualifying observations. Preserve the full `evidence_ids` for withdrawal.
- Let background dreams request a bounded public SQLite view. Rotate older records across restarts, include recent work and linked neighbors, and read earlier agenda proposals separately in chronological order.
- Commit the dream cursor, coactivations and agenda writes together. Reject stale windows when the partition, selected evidence or cursor changes.
- Retain unreviewed records when a dream can use only part of its page. A smaller prompt no longer leaves the same lower-ranked observations behind every cycle.

### Fixed
- Keep diagnostic status available while SQLite checks its schema and the error hook computes a fault identifier. A concurrent drain can retry after setup finishes.
- Preserve independent support for an observed need when a matching tentative assertion repeats in the same conversation or the evidence history fills up.
- Exclude resolved Ruby exception stacks in the historical two-tag logger format from ordinary recall. Preserve the stored records, tagged issues and structured observations.
- Add two local SQLite indexes for agenda queries and link cleanup. Use physical IDs for scoped quota deletion and skip empty link lists when removing stale references.

## [0.2.7] - 2026-12-23

### Fixed
- Select the accepted contacts behind a goal before applying the domain result limit. Unrelated projects, relationship generations and replayed events can no longer crowd those contacts out of a dream audit.
- Use the existing trace index for receipt-backed contacts. Match historical interactions by their stored input event without rewriting them. Ordinary domain reads retain their existing behavior.

## [0.2.6] - 2026-12-22
### Added
- Bound scheduled decay and tier changes to one configured page per wake. Resume local sweeps after restart with independent SQLite cursors and share the decay allowance with the active host partition.
- Report runner decisions, retention pressure, scope, elapsed time and page progress through the native logger. Keep the explicit full-pass calls available.
- Let foreground SQLite writes proceed while scheduled quota cleanup ranks candidates. Defer stale rankings and retry on the next wake.
- Read bounded contact intervals from retained local interaction traces through `Trace::Client#contact_pattern`. The read requires an exact agent, person, context and relationship generation. It validates event identifiers, ignores replays and returns no message text.
- Configure `extensions.agentic.memory.trace_query.contact_sample_limit` from 1 to 400, with a default of 32. A fresh read reflects committed erasures without a second stored history.
- Accept scoped occurrence receipts for partner interactions and corrections. Retries reuse the retained trace and preserve the original contact time. Conflicting content cannot overwrite an earlier occurrence.
- Let a private work scan include due initiatives, skip busy owners and rotate from the last owner in a single bounded selection.

### Fixed
- Defer scheduled SQLite maintenance after a failed readiness check. The next wake retries the same page without loading the full partition. In-memory stores can keep advancing their own pages.
- Publish local trace views atomically during decay, tier changes, quota enforcement and flush. Preserve overlapping edits, deletes and coactivations across commits and rollbacks. Reject stale reinforcement after erasure. Use explicit writes for edits to local reads in place of the former store mutex.
- Enforce local trace byte quotas using the stored content size. Count and byte eviction share one batch and preserve scoped ownership, firmware, unresolved evidence and pending edits.
- Checkpoint enabled public snapshots after writers drain on cooperating hosts. Retry interrupted saves before storage teardown and publish complete files atomically.
- Bind public recovery once per authorized boot, including late discovery. Reject unreadable snapshots before enabling saves. Event-only integrations now opt in with an explicit trusted bus.
- Keep the configured public store and its decay measurement intact. When Memory uses the default ID, the same timer also updates one bounded public SQLite batch for the host's active agent without pruning. Only a matching boot can read its separate measurement.
- Keep early in-memory rows in place when SQLite connects later. A separate hosted partition can publish its own measurement without inheriting counts from memory.
- Reopen a clean default SQLite store after reconnect. Preserve pending and explicitly supplied views on their original connection and invalidate stale maintenance results.
- Replace raw error episodes and the separate logging worker with bounded local operational counters. Exclude historical logger records from recall and snapshots without migrating or deleting them.
- Report failed diagnostic reads, recovery acknowledgments and writes separately with the original error class and sanitized stack locations. Suppress recursive error capture.
- Bound shutdown by the pending diagnostic groups and retain unacknowledged batches for retry when a write makes no progress.
- Preserve the stored revision and timestamp on unchanged deferred preparations. Continue committing changed retry schedules and actual claims.

## [0.2.5] - 2026-12-22
### Fixed
- Raise `WriteConflict` when a SQLite-backed trace store loses its connection before flush. Keep pending writes and coactivations available for retry.
- Keep unresolved traces and firmware out of quota eviction under both policies. Scope direct in-memory quotas to the selected partition.
- Return `quota_blocked` when protected or pending records prevent compliance. Report unavailable shared storage as a persistence failure.

## [0.2.4] - 2026-12-18
### Added
- Move private preparation, due-work reservation and completion into `Legion::Extensions::Agentic::Memory::WorkRepository`. It uses the existing local SQLite schema and introduces no actor, broker subscription or HTTP route.
- Recheck ownership, generation and revision before storing results. Persist the earliest lease or retry time with its snapshot. Quarantine only the failed revision and queue after rollback.

### Changed
- Limit automatic quota enforcement to one `trace.local_batch_size` batch per tick. Keep the configured cap, eviction policy and timer interval. Report the number evicted and whether the store is within quota.
- Recheck the scoped SQLite count and eligible IDs in the same transaction. Preserve pending writes and links, honor shutdown between batches, and surface persistence failures. Keep surviving references consistent after eviction and retry failed cache writes.
- Bound local decay and tier migration by `trace.local_batch_size`. Release the writer and the store mutex after every batch. Recheck each record before applying maintenance and leave unrelated pending edits for their original writer.
- Configure evidence thresholds, retention, recall defaults, work scans, trace scoring, decay, link budgets, cache lifetimes, quota and snapshot retention under `extensions.agentic.memory`. Existing snapshots keep their schema and replay protections.
- Configure diary limits, initial trace strength and decay, query filters, persistent store confidence, error trace scores and maintenance timers through the same extension settings. Firmware remains permanent. Readers of `STARTING_STRENGTHS` and `BASE_DECAY_RATES` should use `trace.starting_strengths` and `trace.base_decay_rates`.
- Support extra keyword context throughout diary operations. Unbound diary clients follow the active agent while explicitly supplied agents and stores stay pinned.
- Configure trace query limits, walk depth and minimum strength across scoped runners, backends and positional readers. Direct SQL domain reads keep their separate default. Topic and cue relevance are configurable without weakening confirmation eligibility.
- Read all Memory settings from `extensions.agentic.memory` for hosted and standalone clients. Move existing agent, tenant, storage, snapshot and pre-compaction settings to that namespace before upgrading. Changing the active configuration rebinds the default store while explicitly supplied stores remain bound.
- Require `legion-data` 1.11.12 for shared Memory models and connection-bound local models, plus `legion-cache` 1.3.19 for Redis helpers. GAIA supplies its own named mind model to the work repository.

### Fixed
- Use the native settings helper, Redis operations, logging hooks and exception handling. Keep the logger intact across error tracer restarts and flush each recorded trace once.
- Bind local traces, associations and diary entries to the active SQLite connection. Read learning readiness directly from the running GAIA agent. Preserve the public storage API and report failed SQL deletions and reinforcement writes.
- Verify storage readiness through the named models on the active connection. Missing migrations and insufficient write privileges still prevent selection of an unavailable backend.
- Register the diary migrations when a standalone diary client or runner loads, including before extension discovery.

## [0.2.3] - 2026-12-18
### Added
- Add scoped, serializable partner knowledge over open Unicode topics, supporting independent evidence, relevant recall and bounded recent conversational references.
- Restrict reviewed recall to explicitly grounded references and new evidence bound to the exact input and conversation. Exclude incidental word or substring overlap from independent retrieval.
- Preserve a reviewed work approach only for explicit preferences. Older snapshots remain readable, and corrections or withdrawal clear the previous approach.
- Separate tentative and contradictory hypotheses from facts. Support explicit confirmation, supersession, rejection and forgetting without retaining input transcripts or raw evidence spans.

### Changed
- Use the native nested extension settings in standalone and hosted memory clients. The native settings and logging helpers require `legion-settings` 1.4.5 and `legion-logging` 1.5.0 or later.
- The scoped `trace` lookup accepts keyword arguments and retains `get_trace` for existing callers. Direct client and runner imports load their storage dependencies.
- Store operations accept named arguments. The existing positional store protocol remains available to independently released clients.

### Fixed
- Report storage failures through the framework exception handler without publishing database text or private payloads. Programming errors propagate.
- Check the authoritative shared SQL row before trusting a cached trace. Restrict updates by tenant, agent and current owner tags. Read associations in both directions and apply result limits only to visible rows.
- Check both public endpoints before writing a shared link. Exclude hidden records from quota counts and protect firmware from automatic eviction. Legacy storage calls still accept positional trace hashes and optional context.
- Preserve child IDs in existing metadata when a shared table lacks the dedicated column. Older optional GAIA hosts without a scoped mind or learning policy skip lifecycle snapshots.
- Reject placeholder owners, malformed identifiers and nested private session data in snapshots. Restore optional Self state with explicit `data:` arguments.

## [0.2.2] - 2026-12-18
### Fixed
- Keep private memory operations in local SQLite under a stable agent and a verified human. Match every owner tag exactly before ranking, linking, reinforcing, or erasing. Missing ownership or local storage fails closed.
- Persist only dirty fields, explicit deletions and coactivation increments. Independent stores no longer replace an entire partition or resurrect a deleted trace on flush.
- Bind startup and shutdown snapshots to the active GAIA agent even when extension discovery follows boot. Restore only public traces once per ready agent runtime, into an empty matching partition. Private sessions stay in GAIA storage.
- Preserve the published 60-second decay interval for the actor and cumulative age calculations. Maintenance cannot increase trace strength.
- Preserve Unicode and timestamp offsets through local restart. Run the SQLite persistence coverage as part of the full suite.

### Compatibility
- Private trace callers must supply `identity:` and `agent_id:` or a configured non-default agent ID. Unscoped reads omit private traces. Existing public trace callers keep their default storage behavior.

## [0.2.1] - 2026-12-16
### Fixed
- Enforce trace-count quotas across mixed trace types in local, cache-backed, and SQL stores with least-recently-used or lowest-confidence eviction. Preserve optional type-restricted SQL eviction and tenant/agent isolation (#46).
- Flush quota deletions at the consolidation runner boundary so removed traces and surviving association updates remain removed after reload (#46).
- Normalize missing confidence to zero and missing reinforcement time to the epoch in SQL eviction ordering, matching local/cache stores and deterministic trace-ID tie-breaking (#46).

## [0.2.0] - 2026-10-29
### Changed
- Partition fallback-cache traces, indexes, and associations by agent. Ambiguous legacy global cache history is not hydrated; existing global keys are left untouched and a warning explains the cold start.
- Do not roll cache-backed deployments back to unpartitioned readers without controlled cache recovery: old readers cannot see new partitioned writes and can expose surviving global history.
### Fixed
- Apply trace, domain, and identity selectors before ranking, limiting, or reinforcement; explicit empty candidates select nothing and duplicate candidates reinforce only once.
- Preserve ranked `{ trace:, score: }` results and legacy omitted-identity behavior. Explicit anonymous identity excludes partner/owner-scoped traces.
- Derive default decay age from persisted last reinforcement time using the existing 60-second interval, preserving explicit age overrides and preventing maintenance from increasing strength.
- Persist deletion of surviving association references and restore scoped coactivation progress across cache restarts.

## [0.1.42] - 2026-08-03
### Changed
- Surface previously silent errors from trace recording, queue draining and shutdown as warnings to avoid recursive error capture.

## [0.1.41] - 2026-07-22
### Added
- `Runners::Traces#erase_partner!(identity:)` — deletes all traces tagged `partner:<identity>` and `owner:<identity>`; returns `{ erased: true, identity:, count: }`. Prep for H8 death protocol cascade (Phase 4.5 contract gate gap).

## [0.1.40] - 2026-06-17
### Fixed
- **Critical performance fix:** Trace store `snapshot_dirty_state` no longer serializes ALL traces to JSON on every flush — replaced boolean `@traces_dirty` flag with per-trace `@dirty_trace_ids` Set so only modified traces are serialized (O(changed) instead of O(total))
- `load_from_local` no longer re-serializes every trace on boot — stores raw DB rows directly in `@persisted_trace_rows`
- `persist_dirty_traces` now handles explicit deletion tracking via `@deleted_trace_ids` Set
- Eliminates 97%+ single-core CPU usage caused by `decay_cycle` triggering full-store JSON serialization every 60 seconds

## [0.1.39] - 2026-06-01
### Fixed
- `ErrorTracer` now guards against infinite recursion — if downstream trace storage triggers error/fatal logging, the `tracing?` thread-local flag prevents re-entry
- `ErrorTracer` background worker thread now terminates cleanly — `setup` registers an `at_exit` hook, and a new `shutdown` method pushes the `:stop` sentinel to the queue (previously the thread ran forever with no shutdown path)
- `HotTier.serialize_trace` now preserves all trace fields (was only serializing 9 out of 25+) — adds `base_decay_rate`, `emotional_valence`, `emotional_intensity`, `origin`, `source_agent_id`, `domain_tags`, `associated_traces`, `child_trace_ids`, `reinforcement_count`, `unresolved`, `consolidation_candidate`, `last_decayed`, `created_at`, `encryption_key_id`, `parent_trace_id`
- `HotTier.deserialize_trace` reconstructs all fields with proper type coercion (arrays via JSON, booleans, integers, symbols, timestamps)
- `PostgresStore#deserialize_trace` now reads `child_trace_ids` from the DB column instead of hardcoding `[]` — children are no longer silently lost on retrieval
- `PostgresStore#serialize_trace` now writes `child_trace_ids` to the DB row
- `PostgresStore#map_update_fields` now maps `child_trace_ids` to the `:child_trace_ids` column (was `nil`, silently dropping partial updates)
- `PostgresStore#retrieve_by_domain` uses PostgreSQL JSONB `@>` containment operator for exact array-member matching instead of `LIKE` — eliminates full table scans and substring false positives (e.g., `%auth%` matching `oauth`)
- `Consolidation#erase_by_type` now uses `batch_delete_by_type` on PostgresStore, avoiding loading all matching traces into Ruby memory before deleting one-by-one (O(100k) heap allocation → O(1) SQL delete)

## [0.1.38] - 2026-05-27
### Fixed
- `PostgresStore#parse_json_or_raw` now requires matching start/end delimiters (`{}`/`[]`) before attempting JSON parse — eliminates 100k+/day error log spam from bracket-prefixed text content (e.g. `[trace_persistence] ...`) that triggered a self-amplifying feedback loop via RabbitMQ logging
- `PostgresStore#parse_json_array` applies same delimiter guard
- Removed error-level logging from JSON parse fallback path — non-parseable content is the expected "or_raw" code path, not an error condition

## [0.1.37] - 2026-05-17
### Added
- `Memory::Diary` sub-module — per-agent chronological session diary with write, read, and search.
- `DiaryStore` backed by `Legion::Data::Local` (SQLite) with agent-scoped isolation.
- Local migration `20260517000001_create_memory_diary_entries` for diary table.
- `Diary::Client` and `Runners::Diary` for runner integration (write_diary, read_diary, search_diary, diary_stats).
- Module-level convenience API: `Memory::Diary.write`, `.read`, `.search`.

## [0.1.36] - 2026-05-17
### Fixed
- `PostgresStore#db_ready?` now checks `Legion::Data.can_write?(:memory_traces)` before attempting writes, preventing `PG::InsufficientPrivilege` errors when connected with a read-only role.
- `Trace.postgres_available?` also checks INSERT privilege so `create_store` correctly falls back to a local store instead of selecting PostgresStore and failing at runtime.

## [0.1.34] - 2026-05-08
### Fixed
- Deferred GAIA heartbeat maintenance no longer initializes the shared trace store just to return a deferred summary, avoiding idle local trace table scans.
- `Store#parse_db_content` now returns bracket-prefixed raw trace/log text without JSON parse attempts or malformed JSON debug noise while still parsing real JSON objects and arrays.

## [0.1.35] - 2026-05-15
### Fixed
- Normalize trace affect fields before persisting through in-memory, cache, local SQLite, and Postgres stores so string-backed values do not crash or silently collapse to `0.0`.
- Preserve numeric `emotional_valence` across local trace persistence and normalize legacy structured payloads when they are reloaded.

## [0.1.33] - 2026-05-07
### Fixed
- `PostgresStore#parse_json_or_raw` no longer attempts JSON parse on plain-text content — checks for `{`/`[` prefix before parsing, eliminating ERROR log spam during bulk reads with mixed content types
- `PostgresStore#parse_json_array` now guards against nil/empty strings before parsing
- `Store#parse_db_json` now short-circuits on nil/empty columns (domain_tags, associations, child_ids, emotional_valence) before attempting parse, fixing ERROR spam on traces with sparse optional fields

## [0.1.32] - 2026-05-07
### Fixed
- Trace association retrieval now snapshots associated traces under the store mutex before filtering.
- Local trace restore preserves symbol keys for JSON fields that are consumed as symbol-keyed hashes.

## [0.1.31] - 2026-04-27
### Added
- Add a heuristic pre-compaction memory save path and synchronous pre-compaction event listeners for `chat.pre_compact`, `context.pre_compact`, and `conversation.pre_compact`.

### Fixed
- Require `legion/logging` and `legion/cache/helper` before `CacheStore` includes helper APIs, preventing `log` or cache helper methods from being skipped when the file is loaded directly.
- Pass `CacheStore` TTL values through `cache_set` as keywords so flushes work with the shared cache helper API.

## [0.1.30] - 2026-04-27
### Fixed
- Local trace persistence now writes only changed trace rows instead of upserting every trace in the partition for a one-trace update.
- Local association persistence now stores `partition_id` and restores associations by partition, avoiding a startup query with one giant trace-id `IN (...)` list.

## [0.1.29] - 2026-04-22
### Fixed
- `parse_db_content` no longer attempts JSON parse on plain-text content — checks for `{`/`[` prefix before parsing, returns raw string for non-JSON content without logging errors

## [0.1.28] - 2026-04-22
### Fixed
- Snapshot save/restore now logs warnings when Self/Affect module methods are unavailable instead of silently skipping
- 26+ silent rescue blocks in trace persistence layer (postgres_store, store, hot_tier) now log errors via `log.error`
### Changed
- CLAUDE.md updated to document all 16 actors (was 5) and CommunicationPattern sub-module

## [0.1.27] - 2026-04-17
### Fixed
- Add missing `Legion::Logging::Helper` include to `CacheStore` — resolves `NameError: undefined local variable or method 'log'` crash on startup when Memcached is available (#23)

## [0.1.26] - 2026-04-15
### Changed
- Set `mcp_tools?`, `mcp_tools_deferred?`, and `transport_required?` to `false` — internal cognitive pipeline extension

## [Unreleased]

### Fixed
- fix retrieve_ranked to return Hash with traces key instead of bare Array for GAIA phase wiring
- add respond_to? guards in Quota#enforce! for store methods not present on all backends
- add lazy default_engine initialization in CognitiveImmuneMemory runner

## [0.1.24] - 2026-04-03

### Fixed
- Wrap `save_to_local` persist in a single SQLite transaction — 32K individual lock acquisitions become 1
- Use `insert_conflict(:replace)` instead of SELECT-then-INSERT/UPDATE per trace

## [0.1.23] - 2026-04-03

### Fixed
- Sanitize trace content before SQLite persist: force-decode to BINARY then re-encode UTF-8, strip null bytes — prevents `unrecognized token` SQL errors from unescaped characters

## [0.1.22] - 2026-04-03

### Changed
- Refactor `Store#save_to_local` into `snapshot_dirty_state`, `persist_dirty_traces`, `persist_dirty_associations`, and `clear_dirty_flags` helpers to reduce cyclomatic/perceived complexity
- Restructure `Consolidation#decay_cycle` early return to satisfy `RunnerReturnHash` cop
- Add exception capture and logging to `Consolidation#trace_count` rescue clause

## [0.1.21] - 2026-04-01

### Changed
- `ErrorTracer.record_trace` now dispatches `Trace.shared_store` writes/flushes in a background `Thread.new` — error/fatal logging hooks no longer block the calling Puma thread, regardless of store backend (Postgres, CacheStore, or in-memory)
- Debounce check remains synchronous; only the store write and flush go async

## [0.1.20] - 2026-03-31

### Added
- CommunicationPattern sub-module for Phase C relational intelligence
- PatternAnalyzer: time-of-day/day-of-week histograms, channel preference, topic clustering, consistency scoring
- CommunicationPattern runner: update_patterns, analyze_patterns, pattern_stats
- Apollo Local persistence for communication pattern state

## [0.1.19] - 2026-03-31

### Fixed
- `postgres_store.retrieve_by_domain` now accepts `min_strength:` keyword to match in-memory store interface
- `postgres_store.all_traces` now accepts `min_strength:` keyword to match in-memory store interface
- Both methods now filter by strength in the SQL query for consistency with Store and CacheStore

## [0.1.18] - 2026-03-30

### Fixed
- fix `NameError: undefined local variable or method 'log'` in ErrorTracer.setup by replacing `log.info` with `Legion::Logging.info` — singleton module context has no `Legion::Logging::Helper` mixin

## [0.1.17] - 2026-03-30

### Changed
- update to rubocop-legion 0.1.7, resolve all offenses

## [0.1.16] - 2026-03-29

### Fixed
- Add `=> e` capture and `Legion::Logging.error` call to all bare `rescue StandardError` clauses in `memory.rb` to satisfy rescue-logging lint rule
- Fix `Lint/ShadowedException` in `snapshot.rb`: replace `rescue NameError, NoMethodError` with `rescue NameError` (`NoMethodError` is a subclass of `NameError`)
- Refactor `Snapshot#distribute_state` into dedicated helper methods to reduce cyclomatic/perceived complexity below threshold

## [0.1.15] - 2026-03-26

### Changed
- fix remote_invocable? to use class method for local dispatch

## [0.1.14] - 2026-03-26

### Fixed
- `PostgresStore#serialize_trace` and `#map_update_fields` now strip null bytes (`\x00`) from all string fields before INSERT/UPDATE. PostgreSQL text columns reject null bytes, causing `string contains null byte` errors when content from external sources (e.g., Teams Graph API) contains embedded nulls

## [0.1.13] - 2026-03-26

### Fixed
- `PostgresStore#serialize_trace` omitted `agent_id` column, causing `PG::NotNullViolation` on every insert against PostgreSQL (migration 022 declares `agent_id null: false`). Constructor now accepts `agent_id:` with fallback to `Legion::Settings.dig(:agent, :id)` or `'default'`
- `Trace.create_store` factory now resolves and passes `agent_id` to PostgresStore
- Spec schema for PostgresStore now includes `agent_id` column matching production migration

## [0.1.12] - 2026-03-26

### Fixed
- `PostgresStore#store` used SQLite-specific `insert_conflict(:replace)` which fails on PostgreSQL with `TypeError: no implicit conversion of Symbol into Integer`. Replaced with proper `insert_conflict(target: :trace_id, update: ...)` syntax that generates correct `ON CONFLICT` SQL

## [0.1.11] - 2026-03-25

### Added
- `Helpers::HotTier` module: Redis hot-tier cache in front of PostgresStore using `Legion::Cache::RedisHash`. Stores traces as Redis hashes with 24-hour TTL, maintains a sorted-set index per tenant, and provides `cache_trace`, `fetch_trace`, and `evict_trace` operations
- `PostgresStore#retrieve` checks hot tier first; falls through to DB on miss and populates hot tier on DB hit
- `PostgresStore#store` writes through to hot tier after successful DB write
- `PostgresStore#delete` evicts from hot tier before DB delete
- `PostgresStore#update` evicts stale hot-tier entry after DB update
- 32 new specs covering HotTier interface, serialize/deserialize round-trip, availability guard, and all four PostgresStore integration points

## [0.1.10] - 2026-03-25

### Added
- `Helpers::PostgresStore`: write-through durable store backed by Legion::Data (PostgreSQL or MySQL), scoped by tenant_id. Implements full store interface: store, retrieve, retrieve_by_type, retrieve_by_domain, all_traces, delete, update, record_coactivation, associations_for, walk_associations, delete_lowest_confidence, delete_least_recently_used, firmware_traces, flush (no-op), db_ready?
- `create_store` in `Trace` module now selects PostgresStore when a PostgreSQL or MySQL connection is available with both required tables; falls back to CacheStore or in-memory Store
- `postgres_available?` and `resolve_tenant_id` private helpers on `Trace` module
- 46 new specs covering all PostgresStore methods using an in-memory SQLite DB

## [0.1.9] - 2026-03-25

### Added
- Periodic actors for 10 sub-modules: Archaeology (decay), Compression (maintenance), Echo (decay), EchoChamber (decay), ImmuneMemory (decay), Nostalgia (maintenance), Palimpsest (decay), Reserve (maintenance), SemanticPriming (decay), SemanticSatiation (recovery) (closes #1)
- Quota enforcement actor for Trace (runs every 300s, calls enforce_quota) (closes #2)
- Runner methods: `decay_all` for Archaeology and EchoChamber, `enforce_quota` for Trace::Consolidation

### Fixed
- Add Mutex synchronization to trace Store and CacheStore for thread safety during concurrent tick cycles

## [0.1.7] - 2026-03-24

### Fixed
- Add Mutex synchronization to CacheStore for thread-safety across concurrent store/iterate/flush operations
- Add rescue blocks to `flush_associations` and `flush_index` for graceful handling of oversized cache entries

## [0.1.6] - 2026-03-23

### Fixed
- Fix trace migration path registration (`'memory/local_migrations'` -> `'trace/local_migrations'`)
- Refactor CacheStore from single-blob storage to per-trace individual cache keys with index, preventing OOM on flush

### Changed
- CacheStore now uses `legion:memory:trace:<uuid>` keys instead of serializing all traces into one key
- Dirty set tracking replaces dirty flag for more efficient selective flushing
- Batch flush in groups of 500 traces

## [0.1.5] - 2026-03-22

### Changed
- Add legion-logging, legion-settings, legion-json, legion-cache, legion-crypt, legion-data, legion-transport as runtime dependencies
- Update spec_helper with real sub-gem helper stubs replacing manual Legion::Logging and Helpers::Lex stubs

## [0.1.3] - 2026-03-22

### Fixed
- Fix `Trace::Helpers::Decay` crash when `last_reinforced` is a String after cache round-trip (added `ensure_time` coercion in `compute_storage_tier` and `compute_retrieval_score`)

## [0.1.2] - 2026-03-20

### Added
- `Trace::Helpers::Snapshot`: cognitive state persistence with MessagePack serialization and SHA-512/Ed25519 signing
- Snapshot save, restore, list, and prune operations with auto-prune on save
- GAIA lifecycle hooks: auto-save on `service.shutting_down`, auto-restore on `gaia.started`
- `msgpack` gem dependency

## [0.1.1] - 2026-03-18

### Changed
- Enforce NODE_TYPES validation in SemanticPriming::PrimingNetwork#add_node (returns nil for invalid types)

## [0.1.0] - 2026-03-18

### Added
- Initial release as domain consolidation gem
- Consolidated source extensions into unified domain gem under `Legion::Extensions::Agentic::<Domain>`
- All sub-modules loaded from single entry point
- Full spec suite with zero failures
- RuboCop compliance across all files
