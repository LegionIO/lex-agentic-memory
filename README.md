# lex-agentic-memory

Memory storage, retrieval and consolidation under `Legion::Extensions::Agentic::Memory`.

## Overview

`lex-agentic-memory` provides agent-scoped trace storage, partner
knowledge, a session diary and private work reservations.

## Sub-Modules

| Sub-Module | Purpose |
|---|---|
| `Legion::Extensions::Agentic::Memory::PartnerKnowledge` | Reversible multilingual partner facts, hypotheses, and conversation references |
| `Legion::Extensions::Agentic::Memory::WorkRepository` | Private local preparation, reservations and revision-checked completion |
| `Legion::Extensions::Agentic::Memory::Diary` | Agent-local session entries with chronological reads and text search |
| `Memory::Trace` | Memory trace storage, power-law decay, Hebbian association, tiered retrieval |
| `Memory::Episodic` | Baddeley & Hitch episodic buffer — integrates working memory channels |
| `Memory::Semantic` | Long-term conceptual knowledge — spreading activation |
| `Memory::SemanticPriming` | Prior exposure boosts retrieval speed for related concepts |
| `Memory::SemanticSatiation` | Repeated activation reduces salience — cognitive desensitization |
| `Memory::SourceMonitoring` | Attribution of memories to origin source |
| `Memory::Transfer` | Knowledge transfer between domains |
| `Memory::Archaeology` | Excavates dormant or deeply buried traces |
| `Memory::Paleontology` | Excavating old knowledge layers |
| `Memory::Palimpsest` | Layered memory overwriting — recovering original layers |
| `Memory::Compression` | Memory compression for storage efficiency |
| `Memory::Hologram` | Distributed memory storage with holographic properties |
| `Memory::Offloading` | Externalizing memory to reduce cognitive load |
| `Memory::Nostalgia` | Nostalgic retrieval bias — past warmth enhancement |
| `Memory::Echo` | Echo/resonance of past experiences |
| `Memory::EchoChamber` | Self-reinforcing memory patterns |
| `Memory::ImmuneMemory` | Immune-style memory for threat patterns |
| `Memory::Reserve` | Cognitive reserve capacity |
| `Memory::CommunicationPattern` | Tracks temporal and channel communication patterns across traces; exposes `update_patterns`, `analyze_patterns`, `pattern_stats` |

## Actors

The 16 actors below use the following default intervals. Set a positive integer
in `extensions.agentic.memory.interval_seconds.<component>` for each of the
first 13. For example, `interval_seconds.semantic_priming` defaults to 30.
Trace uses its own decay, quota and tier migration settings.
If an interval is invalid, the host logs the construction error and leaves
that timer disabled until the configuration is corrected and the actor restarted.

- `Memory::Archaeology::Actor::Decay` — every 120s
- `Memory::Compression::Actor::Maintenance` — every 300s
- `Memory::Echo::Actor::Decay` — every 60s
- `Memory::EchoChamber::Actor::Decay` — every 60s
- `Memory::Episodic::Actor::Decay` — every 15s
- `Memory::ImmuneMemory::Actor::Decay` — every 60s
- `Memory::Nostalgia::Actor::Maintenance` — every 120s
- `Memory::Palimpsest::Actor::Decay` — every 60s
- `Memory::Reserve::Actor::Maintenance` — every 60s
- `Memory::Semantic::Actor::Decay` — every 300s
- `Memory::SemanticPriming::Actor::Decay` — every 30s
- `Memory::SemanticSatiation::Actor::Recovery` — every 60s
- `Memory::SourceMonitoring::Actor::Decay` — every 60s
- `Legion::Extensions::Agentic::Memory::Trace::Actor::Decay` — every 60s by default
- `Legion::Extensions::Agentic::Memory::Trace::Actor::Quota` — every 300s by default
- `Legion::Extensions::Agentic::Memory::Trace::Actor::TierMigration` — every 300s by default

## Installation

```ruby
gem 'lex-agentic-memory'
```

## Private work storage

`Legion::Extensions::Agentic::Memory::WorkRepository` is an in-process mixin for
the trusted local store. GAIA supplies the `Legion::Data::Model::Local::Gaia::Mind`
class, scoped agent key and snapshot validation. No job arguments, private content or claims are sent
to a broker.

Each `prepare_next` or `reserve_work(now:)` call handles at most one healthy
owner. The `work_repository.max_pending_scan` setting limits the rows checked
per call when corrupt revisions need quarantine. The default and upper bound
are eight. A later call can continue the scan. The reservation block records
the lease or retry time in the snapshot.
Run external work only after the revision-checked write is acknowledged. Before applying a result,
`finish_work(owner:, generation:)` reads the current native row revision.
The caller checks the project, epoch and lease inside the block. Returning
`nil` leaves the snapshot unchanged. The snapshot and scheduling fields share
one native conditional update. Other effects performed by a caller are not
rolled back with that update and need their existing owner recovery protocol.
This named-model boundary requires released `legion-data` 1.11.26 or newer.
Existing GAIA readers can continue composing the genuine `work_rows` named-model
query within their own operation; it carries no database argument.

Pass `due_by:` to `prepare_next` to consider pending work and due initiatives
together. `exclude_owners:` keeps busy owners out of the scan. `after_owner:`
continues in owner-key order and wraps once. A corrupt revision in a combined
selection suspends both scheduling flags for that revision. Omitting these
options keeps the original pending-only selection.

A preparation that returns `nil` and leaves both the encoded snapshot and
its scheduling fields unchanged preserves the revision and update time.
Changed retry times, repaired scheduling fields and accepted claims still
persist together in that acknowledged conditional update.

## Semantic partner memory

`Legion::Extensions::Agentic::Memory::PartnerKnowledge` reduces structured
Language observations to a serializable Hash. GAIA owns the transaction and
supplies SHA-256 digests for the agent/person/context scope, the conversation
and the authenticated input event. The reducer has no global store or model calls.

```ruby
context[:knowledge] = Legion::Extensions::Agentic::Memory::PartnerKnowledge.observe(
  state: context[:knowledge], turn: interpreted_turn,
  scope: scope, evidence_id: event_digest, conversation: conversation_digest
)
related = Legion::Extensions::Agentic::Memory::PartnerKnowledge.recall(
  state: context[:knowledge], scope: scope, turn: next_turn, conversation: conversation_digest
)
```

Topics and cues are Unicode text. Inputs contain short neutral descriptions
of preferences, interests, needs or opportunities. By default one explicit observation
with extraction confidence of at least 0.8 qualifies. Inference needs
matching evidence at 0.7 or higher in two separate conversations.
Each conversation contributes at most one vote. Direct evidence has priority,
followed by qualifying inferences and then tentative observations. This order
also applies when the evidence limit is reached.
Established inferred needs and opportunities expose `support_ids` for the
independent observations that meet the current `support_threshold`. The
`evidence_ids` list still includes tentative observations for withdrawal. These
selections are recomputed on read and require no snapshot changes.
Schema 1 remains the default writer. This release also reads and explicitly
writes schema 2, where each evidence item retains `basis`, `occurred_at` and
`speaker`. Supply these as trusted `observe` or `feedback` keywords, outside
the interpreted turn. A basis contains up to six original source tuples
`[source_kind, origin_ref, source_revision]`; references are opaque data.
Unknown ancestry is `[]` with unknown occurrence time and speaker left nil.
It supplies no independent vote. Shared original roots or a shared
conversation count once, including transitive overlaps; a revised source
or another interpretation does not create another witness. The ordinary
review, recall, recent and hypothesis results expose the retained evidence.

```ruby
context[:knowledge] = Legion::Extensions::Agentic::Memory::PartnerKnowledge.observe(
  state: context[:knowledge], turn: interpreted_turn, scope: scope,
  evidence_id: event_digest, conversation: conversation_digest, schema: 2,
  basis: [['accepted_turn', 'event-1', 'revision-1']],
  occurred_at: '2026-12-01T10:00:00Z', speaker: 'speaker-1'
)
```

Deploy this preserving reader before enabling any schema-2 producer.
Conversion preserves existing identities and marks historical ancestry
unknown. The preceding v1-only reader rejects v2 evidence. Once v2 has
been written, this release is the minimum compatible rollback reader;
do not restore the preceding reader or rewrite historical state.
Conflicting values stay out of decisions until clarified. The scores
describe extraction confidence, without granting permission to act.

Only a reviewed explicit preference may carry an optional work approach
(`checklist`, `draft`, `comparison` or `diagnostic_questions`). Missing
labels and tentative claims do not select an approach. A correction replaces
the old label only when the new claim independently supplies one.

An explicit need or opportunity may include an `evidence_requirement`.
Its `source` names the evidence requested by the human, `scope` is either
`item` for each check or `work` for the complete product, and `references`
holds up to six distinct document labels. The existing topic and cue byte
limits apply. A label grants no access to a file or service. The authenticated
caller must verify the original wording and enforce source permissions.
Changing this requirement replaces the fact ID. Ordinary corroboration
cannot remove it. Each work requirement must meet the current
`extensions.agentic.memory.partner_knowledge.direct_threshold`.
Below that threshold, a proposed source cannot create a claim, replace an
existing requirement or confirm a repeat. Earlier snapshots remain readable.

For an explicit checklist need, a reviewed request to show exact passages
beside individual items adds `display: 'verbatim'` to the evidence requirement.

```ruby
{
  deliverable_requirement: { format: 'checklist', criteria: ['Check the setup'] },
  evidence_requirement: { source: 'venue manual', scope: 'item', references: ['venue.md'], display: 'verbatim' }
}
```

The caller verifies the request and checks permission again before showing
a passage. Memory stores only the display choice and source labels. References
alone never opt in. A new request for the same source must cover all its
retained labels to add the choice. Memory compares labels using Unicode
normalization and case folding, keeping their original spelling and order.
If the list contains `venue.md` and `safety.md`, a request for passages
from `VENUE.md` alone leaves the fact and its evidence unchanged, even
when Language also shortens the source phrase to `VENUE.md`.

Repeating just the references keeps the current choice. To remove or
replace part of the list, submit a reviewed `correct` amendment with the
current fact ID. To return to references alone, send that amendment
without `display` in the evidence requirement. A wholly new source
needs its own request.

A change to the requirements of one need leaves other claims on the
same topic unresolved. If two assertions share a summary but name
entirely different documents and different formats or wholly different
criteria, Memory keeps the existing work. Use a distinct description
for separate work or a reviewed `correct` amendment to replace it.

The display choice changes the fact ID. Records without it keep their
existing IDs. Upgrade readers to 0.2.18 or later before writing new records
with this field. Older versions reject snapshots containing the field.

When the human explicitly asks for an independent challenge to a claim,
the same need or opportunity can also carry a `review_requirement`.
The caller verifies the human's words and checks the active text limit.
Memory accepts only the kind and the exact claim, within the existing
320-byte value format.

```ruby
{ kind: 'independent_challenge', claim: 'A restart guarantees exactly one child' }
```

The claim belongs to the standing or project fact. It grants no tool access,
confirms no review and supplies no feedback about the person. The caller
must check citations and bind any later review to the current work.

After Language reviews an explicit standing or project need, that need
can also carry a `deliverable_requirement`. For example, a person can ask
for a checklist for one release procedure.

```ruby
{ format: 'checklist', criteria: ['Check the execution count', 'Verify recovery separately'] }
```

The format can be `checklist`, `comparison`, `draft` or `diagnostic_questions`.
The snapshot holds up to four distinct criteria of at most 320 UTF-8 bytes
each. Use an empty array when the person supplied no criteria. This request
does not set a preferred approach for other work.

Changing a requirement replaces the fact ID. An explicit correction to one
requirement preserves the others on the same work. A replacement of the work
itself must supply its own requirements. Withdrawing the need removes them
together. Existing records without a deliverable requirement keep their IDs.

For a need or opportunity, `feedback(outcome: 'corrected', replacement: ...)`
compares the replacement text exactly, including case and spacing. Repeating
the current value leaves the fact ID, evidence and requirements intact and
does not consume the evidence ID. A different value replaces the work and
starts with its own evidence. Use `observe` with the reviewed change and
the current fact ID to amend a requirement on the same work.

When an amendment supplies one or more reviewed requirements, Memory
compares the resulting set of requirements with the stored set. If the
text and all requirements match exactly, the existing work keeps its ID
and evidence. A changed source, review claim, format or criterion still
replaces the fact. Retry blocked work through the owner's retry action.

An optional block on `observe` receives `unchanged_work_id:` for a single
reviewed amendment that names the current fact and repeats its requirements.
The frozen ID can distinguish a confirmed repeat from an ignored input.
An ordinary mention may update recent references. No ID is yielded for
mixed claims, held or disputed work, expired evidence, a rejected input
or a change to any entry. The returned snapshot keeps its existing shape.
The caller still checks delivery, ownership, permissions and withdrawals.

Pass the current owner’s pending and suspended fact IDs in `held_ids:` to
`observe` and `feedback`. Include the source facts of suspended work. An
unlinked restatement cannot replace the held subject. Expiry and capacity
enforcement leave held rows intact. When all slots are held, the reducer
declines new assertions. The caller must authorize confirmed owner removal
and name the exact fact. Callers that omit the keyword
retain the existing behavior.

- `review` separates usable facts, hypotheses and recent references.
- `recent` supplies a bounded list for follow-up interpretation. `hypotheses` ranks questions for confirmation.
- `feedback` accepts explicit confirmation, correction, rejection, resolution or forgetting by exact scoped ID. A recorded correction invalidates the old ID.
- `forget` removes a fact, supporting labels and its links to episodes. Event hashes can remain to prevent replay.

A reviewed turn's `relevant_ids` are an allowlist, even when empty. The
trusted caller can supply `input_id` to include fresh evidence from that
exact input and conversation. Standalone queries without those fields
require a complete topic match, two distinct exact cues or an explicit
follow-up to one recent referent. Description fragments cannot select facts.

By default each scope retains up to 48 claims, six independent observations per claim,
24 episodes and 128 recent input hashes. Unsupported observations expire
after 128 accepted updates without support. GAIA supplies the durable
replay index, project routing, content filtering and permission checks.
Use the facts as contextual evidence. The current human request takes precedence.

## Private partner traces

The caller must authenticate the human and supply a stable agent ID. Use the
same `agent_id:` and `identity:` for writes, reads, reinforcement, associations
and deletion. A configured non-default `extensions.agentic.memory.agent_id`
can supply an omitted `agent_id:`. An owner tag alone never authenticates a caller.

```ruby
require 'legion/extensions/agentic/memory/trace/client'

client = Legion::Extensions::Agentic::Memory::Trace::Client.new
agent_id = 'agent-a'
identity = 'principal-a'

saved = client.store_trace(
  agent_id: agent_id, identity: identity, type: :semantic, domain_tags: %w[preference owner:principal-a],
  content_payload: { domain: 'format', value: 'plain', source: 'explicit' }
)
if saved[:stored]
  client.retrieve_ranked(agent_id: agent_id, identity: identity, trace_ids: [saved[:trace_id]])
end
```

`trace(trace_id:, agent_id:, identity:)` looks up one record in the authenticated partition.
The original `get_trace` name remains available to existing callers.

Private writes require one or more exact, case-sensitive `owner:<identity>`
or `partner:<identity>` tags. Every such tag must match. Private reads return
only the same owner's rows in that agent's partition. Calls with neither
scope key use the configured public store and omit owned traces. Passing
only an agent ID selects unowned local rows for that partition.

Private operations require the migrated Data Local SQLite database. A
missing database, invalid scope, or failed transaction returns
`success: false` and a reason. No private write falls back to a shared cache,
PostgreSQL, or an in-memory receipt. Legacy records in the `default`
partition are never assigned to a new agent automatically. A verified
identity mapping is required before any deliberate migration.

`retrieve_by_domain` accepts `limit: nil` for a scoped owner.
`retrieve_ranked` returns scored `{ trace:, score: }` entries without
reinforcement. `retrieve_and_reinforce` can restrict reinforcement to
explicit trace IDs and a domain tag. `erase_partner!` removes every
matching row and its links in one transaction, including records tagged
with both prefixes. A successful erase acknowledges this local partition.
Historical backups and records already written to other systems are outside
that acknowledgment.

### Retrying accepted writes

A trusted local host can pass `receipt_id:` to `store_trace` for a verified
`partner_interaction` or `correction` episode. Each call must supply the
authorized agent, person, exact partner tag, context and relationship
generation. The receipt is a 64-character lowercase hexadecimal digest.
Interactions use the accepted input event digest and may supply the original
Unix time in seconds as `occurred_at:`. Corrections require a unique occurrence
digest and the matching feedback and advisory IDs.

The scoped SQLite transaction checks the retained row before inserting. A
retry returns its original trace ID with `stored: true`, `durable: true` and
`replayed: true`. A new write returns `replayed: false`. A changed correction
or conflicting contact returns `receipt_conflict`. Missing transient bond and
affect data on a recovered contact leaves the original row intact. Unscoped
writes cannot use a receipt. The host must still authorize each attempt,
including retries after withdrawal or erasure.

### Contact history

After verifying the person, current project access and relationship generation,
the host can read a bounded interval sample through the in-process trace client.
This method has no runner, HTTP or tool entry point.

```ruby
pattern = client.contact_pattern(
  agent_id: agent_id, identity: identity,
  context_key: context_key, generation: generation
)
```

Use the current project digest or the explicit `'global'` context and the
current relationship generation digest. Both digests use 64 lowercase hex
characters. A missing or invalid scope fails before any lookup. A project
read never falls back to another project or the global context.

Memory reads retained local `partner_interaction` episodes from direct
experience with the exact partner tag and matching payload identity, context
and generation. It verifies the accepted input event digest against the
recorded conversation and exchange before spending a sample slot. Replays
share the timestamp of the first valid copy.
Older rows lacking an event or generation cannot establish a baseline.

On success, `sample_count` is the number of sampled contacts. `intervals`
contains elapsed seconds between consecutive samples, oldest first.
`last_contact_at` is a UTC `Time`, `last_event_id` is the accepted input
digest, and `contact_id` additionally binds it to the agent, owner, context
and generation. All three are nil for an empty sample. Storage failure
returns `success: false`. No message text or raw conversation IDs are returned.

The sample is rebuilt from committed traces. Forgetting a source or erasing
the partner therefore removes its contribution on the next read. A contact
sample grants no permission, records no new observation and sends nothing.
The host must recheck current authorization and the event before acting.
Installation counts, firmware and imported documents supply no contact credit.

### Contacts behind an active goal

When a host has the accepted event digests for a goal, pass them to the
existing domain query. The host must still check access and confirm the
conversation and current goal before using a result.

```ruby
contacts = client.retrieve_by_domain(
  agent_id: agent_id, identity: identity, domain_tag: "partner:#{identity}",
  contact: { context_key: context_key, generation: generation, events: event_ids },
  limit: 2
)
```

The selector applies to direct episodic `partner_interaction` records in the
specified local partition. It matches the context, relationship generation and
accepted input events before the result limit. It does not reinforce any trace.
Current receipts resolve through the trace ID index. Historical contacts use
the original stored event. A replay contributes at most one result.

Supply up to `trace_query.contact_sample_limit` lowercase SHA-256 event IDs.
An empty list selects nothing. An invalid or oversized selector returns
`success: false` and `reason: :invalid_contact`. This read never falls back to
shared storage. Omit `contact` for the original domain query.

### Store clients

The local trace and diary stores use named models bound to the current
SQLite connection. Shared SQL uses `Legion::Data::Model::Memory::Trace`
and `Legion::Data::Model::Memory::Association`. Install `legion-data` 1.11.12
or later and `legion-cache` 1.3.19 or later.

The local, cache and SQL backends accept `write_trace(trace:)`, `trace(trace_id:)`,
`delete_trace(trace_id:)`, `traces_by_domain(domain_tag:)`, `traces_by_type(type:)`,
`record_coactivation!(trace_id_a:, trace_id_b:)` and `associated_traces(trace_id:)`.
Use `client.store` to access the injected or current default backend. Older applications can continue using the existing positional store methods.
Use the trace client above for authenticated partner operations.

The local store publishes immutable snapshots with `concurrent-ruby`. Point
reads return detached records. To change one, read the current record,
apply the edit with `merge`, then pass it to `write_trace(trace:)`. This keeps
the in-process version needed to reject stale edits. Read again before the
next edit. Collection results are read-only. The old local `synchronize`
method is removed.

A store bound to SQLite stages changes until `flush` succeeds. If its connection
disappears or changes, `flush` raises `WriteConflict` and retains pending work.
Retry on the original connection or reconcile against a fresh store before
marking the work complete. A memory-only store without local storage returns
`false` from `flush`. The shared SQL store writes through and its flush is a no-op.

SQLite acknowledges only the edits, deletions and link increments submitted
by the committed transaction. If the caller owns a larger transaction, its
commit or rollback determines the outcome. Edits made during a flush remain
available for the next flush. `pending_changes?` reports outstanding work.

After a host reconnect, the default client opens a clean view on the active
SQLite connection and invalidates the previous decay measurement. It loads
only rows already in the selected file. A stale view with uncommitted changes
or an explicitly supplied store stays pinned. Its client reports a storage
failure while the original handle is unavailable.

## Local compaction

The existing `chat.pre_compact`, `context.pre_compact` and
`conversation.pre_compact` hooks save categorized semantic summaries under
the native `pre_compact.enabled` setting and existing partition controls.
Each summary is a `derived_summary`, retaining original message `basis`,
`speaker` and `occurred_at`, plus a separate processing `saved_at`. A role
label remains `role`; it never supplies an absent speaker. Missing stable
source metadata remains unknown. A stored interpretation supplies no new
independent evidence.

**Breaking in 0.3.0:** `Extractor.extract` is keyword-only: call
`Extractor.extract(transcript: transcript)`. Its category-to-string-array
result is unchanged. Pass `with_sources: true` for attributed entries. The
compaction response retains its legacy `summary` and adds explicit `sources`
for inspection. A stable original session ID makes exact repeated entries
no-ops, including across cold reads. A conflicting saved entry is refused.
Only an acknowledged write followed by a successful local flush counts as
saved; a conflict or false flush returns `success: false`,
`reason: :persistence_failed`, `saved: 0`. No automatic write retry occurs.
Since 0.2.25, compaction saves to Memory without implicitly publishing to
Apollo. Without an explicit `store:`, it uses the existing native local
store for only the summary IDs, preserving unrelated committed and pending
records. Terminal commit publishes only clean new IDs to an already-open
local reader in the same database and scope, so the original client can
recall them without resetting its cache or flushing unrelated work.
An unavailable local database returns a persistence failure;
there is no shared-storage fallback. Explicit store injection retains its
native scope and persistence controls. An open outer transaction is not a
committed save: compaction reports zero saved and withholds publication
until an ordinary later call can reconcile committed rows.
When no `apollo:` writer is supplied, native logging records
`status=not_requested reason=no_writer`; the committed summary and legacy
response remain available. Installing Apollo no longer publishes a personal
summary by default, and Memory does not select a fallback writer.

For an approved project or technical summary, explicitly supply its existing
Apollo writer. The ordinary text, tags, channel and native audience controls
remain in effect. Global promotion uses the native `context` Hash, persisted
as `source_context`, to retain only `origin: 'derived_summary'` and
`is_inference: true`. Publication tags contain only `pre_compact` and the
category. Original source agent, speaker, time and source references stay in
Memory and do not automatically enrich any Apollo payload. Selecting a local
Apollo writer alone does not establish device-only inference or prevent
later promotion; its normal settings and input eligibility still apply.
Equal text may deduplicate at Apollo without replacing the first context.
Full original ancestry is unavailable through that promotion result.

```ruby
Legion::Extensions::Agentic::Memory::Consolidation::PreCompact.before_compact(
  session: approved_project_session, agent_id: 'agent-1', apollo: Legion::Apollo
)
```

Run the normal local migrations before enabling this release. The additive
nullable `source_agent_id` column preserves source-agent identity after
restart. Old rows remain NULL; old narrow updates preserve the added field.
A missing column fails through the native persistence path.

Snapshot lifecycle reservations keep filesystem and SQLite work outside the
state monitor. A shutdown arriving during restore retains that exact boot;
the normal checkpoint retry keeps storage open while restore or save is in
progress. Failed or unacknowledged saves keep their pending checkpoint.
An unreadable restore is finalized without saving over its recovery file.

## Settings

Public snapshots for a ready GAIA agent are enabled by default. Set
`extensions.agentic.memory.snapshot.enabled` to `false` to opt out. The default directory is
`~/.legionio/snapshots`. The `auto_restore_on_boot` and `auto_save_on_shutdown`
options both default to `true` within that section. A disabled learning policy
prevents automatic snapshots. Private sessions and owner-tagged traces are
excluded. A restart restores public traces only into an empty public partition.

After discovery or reload, the host passes the authorized agent ID and a
process-local generation directly to `Snapshot.bind_boot!(boot:)`. This works
when Memory loads after GAIA starts. Repeating discovery for the same boot
does not repeat a restore. An unreadable snapshot blocks automatic saving
until the host successfully binds again. Memory never asks GAIA for its
state or accepts authority from a global startup event.

The host rechecks the active scope with `Snapshot.prepare_checkpoint(boot:)`
before GAIA stops. It calls `Snapshot.checkpoint_after_drain` once its writers
have stopped and before disconnecting local storage on shutdown or reload.
A failed save retains the prepared binding for retry. A successful save
publishes the complete file atomically.

Standalone clients can still use `Snapshot.save_snapshot` and
`Snapshot.restore_snapshot` directly. When upgrading an event-only
integration, explicitly call `Snapshot.register_hooks(events: trusted_bus)`
with a private bus that authenticates its producers. Its `gaia.started` and
`service.shutting_down` callbacks cannot capture writes after that shutdown
notification.

Memory registers `default_settings` once with `legion-settings` for direct
clients, including clients loaded before extension discovery. The hosted
extension uses the same namespace. Explicit values including `false`, zero
where valid, and a null tenant survive the defaults merge.

**Before upgrading**, move existing values to the nested keys below.
Top-level agent, data, memory, snapshot and GAIA settings no longer supply
Memory defaults. A configured agent ID must identify the same partition as
before. Confirm the tenant ID before using shared SQL.

| Key under `extensions.agentic.memory` | Default | Usage |
| --- | --- | --- |
| `agent_id` | `default` | Set a stable non-default ID for private operations or pass one explicitly. |
| `tenant_id` | null | Select the tenant in shared SQL. |
| `trace_store` | `local` | Use `shared` to prefer shared storage for public traces. |
| `pre_compact.enabled` | true | Save extracted session summaries before compaction. |
| `snapshot.enabled` | true | Enable lifecycle snapshots for public traces; set false to opt out. |

```json
{
  "extensions": {
    "agentic": {
      "memory": {
        "agent_id": "agent-a",
        "tenant_id": "tenant-a",
        "trace_store": "local",
        "snapshot": { "enabled": true }
      }
    }
  }
}
```

Local SQLite partitions, cache keys and snapshot directories use the agent
ID. Use separate agent IDs and storage for different tenants. The local store
uses the existing schema.

Changing the configured agent, tenant or backend selects a fresh default
store on the next use. Pass a store explicitly to keep a client bound to that
store. Save any in-memory work before switching. Memory checks the current
snapshot policy at binding, preparation and save time.
Set `snapshot.max_count` to a positive integer to change how many snapshots
to keep per agent and snapshot kind. The default is 10.

### Diary

Set these nonnegative integers under `extensions.agentic.memory.diary`.
The module, client and local store read the same live settings.

| Key | Default | Effect |
| --- | --- | --- |
| `default_limit` | 20 | Read or search result count when the caller omits `limit:` |
| `max_limit` | 200 | Cap on both explicit and default result counts |
| `max_content_size` | 65536 | Maximum characters stored per new entry |

Zero result limits return no entries. A zero content limit keeps only the
entry metadata. Changing a limit leaves existing entries intact.
Unbound clients use the active agent. Pass `agent_id:` or `store:` to
`Legion::Extensions::Agentic::Memory::Diary::Client.new` to pin an owner.

### Partner learning

These keys are under `extensions.agentic.memory.partner_knowledge`.

| Key | Default | Accepted values |
| --- | --- | --- |
| `direct_threshold` | 0.8 | 0.8 to 1 for explicit evidence |
| `support_threshold` | 0.7 | 0.7 to 1 for each independent inference |
| `support_count` | 2 | 2 to `max_evidence` separate conversations |
| `topic_relevance`, `cue_relevance` | 0.95, 0.8 | Confirmation scores from 0 to less than 1. Cue relevance cannot exceed topic relevance. |
| `max_entries` | 48 | 1 to 48 claims |
| `max_evidence` | 6 | 2 to 6 observations per claim |
| `max_episodes` | 24 | 1 to 24 episodes |
| `inference_window` | 128 | 1 to 128 accepted inputs since last support |
| `recall_limit`, `hypothesis_limit`, `recent_limit` | 3, 1, 5 | 1 to 8 per operation. Explicit `limit:` still wins within the eight-item protocol cap. |

A grounded reference scores 1 for confirmation. Topic and multi-cue scores
calibrate questions without changing the order of matches. One matching cue
or a recent mention alone cannot turn a hypothesis into a question.

Stricter confidence thresholds take effect at the next review. They preserve
the stored record and the original rules for corrections, withdrawals and
forgetting. Reduced retention limits apply at the next accepted update.
Older valid snapshots remain readable. The 128-input replay check and veto
history keep their full capacity. Invalid policy values raise `ArgumentError`.

### Trace settings

Use positive integer seconds for durations under `extensions.agentic.memory.trace`.

| Keys | Defaults | Meaning |
| --- | --- | --- |
| `tick_interval`, `retrieval_recency_half` | 60, 3600 | Decay interval and retrieval half-life |
| `tier_migration_interval` | 300 | Seconds between storage tier maintenance runs |
| `default_confidence` | 0.5 | Starting confidence from 0 to 1 for ordinary traces |
| `hot_tier_window`, `warm_tier_window` | 86400, 7776000 | The warm window must be at least as long as the hot window |
| `cache_ttl`, `hot_ttl` | 86400, 86400 | Shared cache and Redis hot tier lifetime |
| `cache_batch_size`, `local_batch_size` | 500, 400 | Positive integers up to 500 and 400 respectively |
| `coactivation_threshold`, `max_associations` | 3, 20 | Positive count to form a link and 1 to 20 links per local or cached trace |
| `prune_threshold`, `association_bonus` | 0.01, 0.15 | Scores between 0 and 1 |
| `emotional_weight`, `reinforcement_amount`, `imprint_multiplier` | 0.3, 0.1, 3 | The first two range from 0 to 1. The multiplier is at least 1. |

Set individual entries in `trace.starting_strengths` and `trace.base_decay_rates`
for new traces. These maps replace the former Ruby constants. Strength
ranges from 0 to 1 and decay rates are nonnegative. Existing traces retain
their persisted values. Firmware always starts at full strength with zero decay.

| Trace type | Starting strength | Base decay rate |
| --- | --- | --- |
| `identity` | 1 | 0.001 |
| `procedural` | 0.4 | 0.005 |
| `trust` | 0.3 | 0.008 |
| `semantic` | 0.5 | 0.01 |
| `episodic` | 0.6 | 0.02 |
| `sensory` | 0.4 | 0.1 |

The separate `batch_decay` section defaults to `rate` 0.999 and
`min_confidence` 0.01, both between 0 and 1. A caller can override either
per batch. `interval_hours` defaults to 1 and is metadata for callers that
schedule batches. Memory starts no additional timer.

The `persistent_store` section controls unkeyed SQL records. The default
`default_limit` is 50 rows, `min_confidence` is 0 and `default_confidence`
is 1. Per-call arguments take precedence, including zero.

### Operational errors

When the host enables Memory tracing, the normal logging hooks group failures
by severity, component, operation and exception class. Older logging producers
that omit structured exception labels fall back to the caller function and
an unknown class. Memory never parses exception text to recover them. It keeps a counter
and first and last occurrence times. It discards log text, caller paths,
exception messages, stacks and user context. The local SQLite partition is
specific to the configured agent and tenant. Its counters cannot participate
in ordinary history, reinforcement, personal learning or snapshots.

The existing decay actor flushes at most one local batch per pass.
`error_tracer.debounce_window` sets the minimum interval between automatic
flushes in seconds (60 by default). Repeat occurrences increment the counter.
`cleanup_threshold` caps pending and stored groups at 500 by default.
The configured trace count and byte limits also bound the operational
partition. `debounce_prefix_length` now limits each technical label to 101
bytes by default. Invalid labels become `unknown`. Legacy confidence, affect
and worker timeout options remain accepted and have no scoring effect.

`Trace::Helpers::ErrorTracer.status` reports pending groups and dropped
occurrences. `recent` returns scoped technical counters. A verified recovery
can call `recover(fault_id:, count:)` with the observed count. An intervening
failure invalidates that acknowledgment. Cooperating hosts drain pending
groups before shutdown or reload. A stalled batch leaves the remaining
groups pending for retry. Without local SQLite the counters stay in memory,
the flush reports `durable: false` and shutdown counts discarded occurrences.

Existing unresolved direct-experience episodes in the old logger format
remain stored and protected. Reads suppress plain-text rows with exactly
the original `error` and derived component tags. Resolved records with the
two tags `error` and `unknown` and a Ruby exception followed by stack frames
are also omitted. Ordinary tagged records remain eligible for their usual
scoped reads. These filters never delete or rewrite history.

## Scoped retrieval and decay

The `extensions.agentic.memory.trace_query` section sets query defaults
for clients, runners and direct store calls. Counts are positive integers.

| Key | Default | Applies to |
| --- | --- | --- |
| `type_limit` | 100 | Type queries across all stores |
| `domain_limit` | 100 | Runner domain queries and direct local or cache reads |
| `contact_sample_limit` | 32 | Most recent distinct contacts considered for a scoped sample, from 1 to 400 |
| `sql_domain_limit` | 50 | Direct SQL domain reads, including positional calls |
| `association_limit` | 20 | Direct neighbors |
| `reinforcement_limit` | 10 | Strongest traces to reinforce |
| `max_hops` | 12 | Depth of an association walk |
| `filter_min_strength` | 0 | Default minimum strength for type, domain and direct neighbor queries |
| `min_strength` | 0.1 | Strength from 0 to 1 for walks, reinforcement and ranked scans without an explicit ID list |

Explicit limits and walk arguments override their defaults. A public domain
query with `limit: nil` uses the runner default. A private domain query with
`limit: nil` returns all matching records in the authenticated local scope.
Query settings leave erasure, maintenance and explicit ID ranking unchanged.

Filtering by domain and identity happens before scoring or limiting candidates.
An empty ID list selects nothing. Duplicate IDs are reinforced only once.
Decay derives cumulative age from persisted `last_reinforced` at the
configured tick interval, which defaults to 60 seconds. An explicit `tick_count:` overrides age. Maintenance
never increases strength.

### Background dreams

Use `client.store(window: :dream)` to sample a cold local SQLite partition.
Each read includes a rotating page of older records, a recent tail and a
bounded set of public neighbors. The client leaves the default shared store
unloaded. A plain `client.store` still returns a full store. Injected stores
and other configured backends retain their existing behavior.

| Setting under `extensions.agentic.memory.dream_window` | Default | Meaning |
| --- | --- | --- |
| `history_limit` | 256 | Physical records per rotating page, 1 to 400 |
| `recent_limit` | 64 | Most recent records considered separately, 0 to 400 |
| `association_limit` | 80 | Additional linked IDs to examine within the hop limit, 0 to 400 |
| `agenda_page_size` | 64 | Records per agenda history query, 1 to 400 |

Supply a positive `history_limit:` to `client.store(window: :dream)` to
lower the rotating page size for a smaller prompt. Zero or nil keeps the
configured size. `view.dream_history_ids` lists the visible records on that
page in physical order. If the prompt fills before the page is consumed,
pass `before_trace_id:` to `view.flush` with the first eligible record left
over. The next page resumes at that record, including after a restart.
Recent and linked records outside the rotating page cannot move this cursor.

Scheduled dreams supply `history_limit:`. This gives them a separate SQLite
window even when ordinary recall has opened the full store. The window checks
the selected sources at commit and publishes new agenda records and links to
the shared store only after commit. Pending edits in the shared store stay
with their writer. Omitting the limit still reuses an already open full store.

Use the same view for reads, link edits and writes. Call
`view.flush(source_ids: ids)` after selection to check the original evidence
and advance the page with the staged writes. A failed transaction preserves
the prior cursor. A journal retry can request the same view on that client
with `client.store(window: :dream, resume: true)`. Discard a missing view
or a `Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::StaleWindow`
and reconsider the evidence on the next cycle.

Reinforcing an unchanged SQLite record preserves its original content and
tag encoding, including older JSON spacing. A concurrent change to the
selected evidence or its ownership still invalidates the held window.

On a bounded view, `dream_agenda_traces(since: time, scopes: [scope])`
streams public semantic proposals in chronological order from the inclusive
timestamp. Pass `since: nil` for the beginning, `newest: true` for reverse
order and include `nil` in `scopes` only when reading legacy unscoped proposals.
Omitting the scope list reads all public proposals in that partition. A
complete store returns nil so callers can use its existing collection.
The local migration adds partial indexes for agenda history and nonempty
trace references. It leaves the underlying records and existing cursors intact.

### Background maintenance

Decay and TierMigration examine **one page per scheduled wake**. Both use
`extensions.agentic.memory.trace.local_batch_size` (400 by default). Their
intervals are `tick_interval` (60 seconds) and `tier_migration_interval`
(300 seconds). A backlog of 124,117 rows takes 311 decay wakes on one local
partition at the defaults. Later arrivals enter the next sweep. Explicit
`decay_cycle` and `migrate_tier` calls retain their full-pass behavior.

SQLite stores a separate cursor for each partition and operation in
`memory_maintenance_cursors`. A restart resumes after the last examined ID
up to the original high-water mark. Rows excluded by ownership, firmware,
or unresolved status count against the allowance without contributing
content. Skipped rows cannot trap the cursor at the start of a partition.
A failed checkpoint rolls back the entire page, including both cached and
newly discovered rows. Cold timers read the page without hydrating the
default store or its association graph.

Other stores retain their cursor for the lifetime of the store instance.
A cache-backed client initializes its index on first use. The timer defers
while that index is unavailable. See `operation=decay` and `operation=tier`
in the Memory logs for elapsed time, examined rows and pending work.
`examined` is a page count. `more` refers to the current sweep.
`remaining` counts selected traces retained after decay.
An overlapping or superseded public cache `flush` raises `IOError` and leaves
the edits pending. Scheduled cache maintenance defers instead.

For local SQLite traces each scheduled page holds one short write transaction.
It rechecks ownership, timestamps and reinforcement before applying changed
strengths, decay times, tiers or prunes. Deleted or concurrently edited rows
are skipped. Ordinary saves keep their original transaction boundaries and
retain any unrelated pending edits.

`Trace.last_maintenance_summary(agent_id:)` returns the last acknowledged decay
page counts and UTC completion time for the matching default store. It returns
`nil` when the requested agent differs or no measurement is available.
The receipt is immutable. Private views, explicitly supplied stores,
interrupted passes and failed writes cannot publish a default measurement.

On a cooperating host, `Trace.bind_maintenance!(boot:)` binds the active
agent's public SQLite partition independently of snapshot settings. If
Memory's `agent_id` is `default`, both partitions share the same allowance.
The less recently serviced partition goes first. Even a page of protected
slots spends a turn, but it publishes no decay measurement. The other uses any
remaining slots. The additional host partition never prunes rows or
changes the configured store, quota limits or tier migration targets.

Local producers can call `Trace.bound_agent_id` to read the current public
agent ID without loading a store. The result is an immutable string or
`nil` when no host is bound, shutdown is in progress, the configuration
differs or SQLite has disconnected or changed. It never supplies a person,
generation, database handle or default agent. Recheck the binding before
committing an observation.

Use `Trace.last_maintenance_summary(agent_id:, generation:)` with the
host's process-local generation to read the completed batch counts. An
empty or partially updated batch produces no new measurement. A matching
explicit agent reuses the normal pass. A different explicit agent or a
shared backend disables hosted measurements. The host releases the binding
before draining writers. Reconnecting SQLite requires a fresh binding.

If a client opened the default store before SQLite connected, its rows
stay in memory. A host can still measure a separate public SQLite
partition. A memory-only pass never counts as a SQLite measurement, even
when the agent IDs match.

## Trace quotas

Configure `extensions.agentic.memory.quota` with positive integer
`max_traces` and `max_bytes` values and an `eviction` policy. Defaults are
10,000 traces, 52,428,800 bytes (50 MiB) and `lru`. The quota actor reads
`interval_seconds` (300 by default). The host delays the start of the quota
timer by `initial_delay_seconds` (15 by default) to reduce overlap with tier
migration and decay. The first quota check runs about 315 seconds after
activation, then every 300 seconds. Set the delay to `0` to start the timer
immediately and run the first check after one interval. The delay must be
a nonnegative integer and applies only when the actor starts.
On hosts where `Every#cancel` does not cancel delayed startup, cancellation
during this window can restart the timer. Set the delay to `0` to avoid
that window until the host handles cancellation.

Since 0.2.6 the local SQLite and in-memory trace stores enforce both limits.
Earlier versions enforced only the count on these backends. The byte budget
covers the serialized `content` column in the authorized view. Strings use
their stored UTF-8 bytes. Arrays and hashes use the bytes of their stored JSON.
The budget excludes tags, links, indexes and SQLite file overhead.
Shared cache and shared SQL trace adapters enforce the count limit. Legacy
adapters exposing only an aggregate byte total use `estimated_traces_per_kib`
(10 per KiB over budget) to estimate additional removals.

`Legion::Extensions::Agentic::Memory::Trace::Quota.new(max_traces:, eviction:)`
supports `:lru` (oldest `last_reinforced`) and `:lowest_confidence` across eligible
trace types in the selected store. Firmware and traces marked `unresolved: true`
count toward the cap but are never eligible for quota eviction. Once a trace
is resolved, the next quota pass can consider it. Missing confidence
sorts as zero, missing reinforcement time as the epoch, and ties sort by trace
ID. Local and cache stores stay partition-scoped. SQL stores stay tenant- and
agent-scoped. Store eviction methods also accept an optional `trace_type:` restriction.

### Scheduled and explicit enforcement

The Quota actor calls `enforce_quota(scheduled: true)`. Each tick can remove
up to `extensions.agentic.memory.trace.local_batch_size` traces (400 by
default). Large backlogs drain over successive ticks. For example, with
10,900 eligible traces and a cap of 10,000, three ticks remove 400, 400
and 100 if no other writes occur. The return value includes `evicted` and
`within_limits`. A full scheduled batch can succeed while more work remains.

Scheduled SQLite LRU ranking walks indexed ranges of trace IDs. Set
`extensions.agentic.memory.quota.ranking_page_size` to an integer from 1 to
10,000 (default 5,000) to bound each new range of physical IDs. Each query
also considers the oldest candidates from earlier ranges, up to the current
eviction allowance (400 by default). Smaller ranges give other work more
opportunities to run. The eviction order, byte budget and per-tick removal
limit stay the same.

At 10,004 traces within the byte budget, the default count cap removes four eligible
records. If protected or pending records prevent reaching the target,
the runner returns `success: false`, `reason: :quota_blocked` and
`within_limits: false`. The `evicted` count includes completed removals.
Explicit, authorized erasure remains available independently of quotas.

Scheduled SQLite checks rank from a read snapshot. If another writer changes
the database before deletion, the actor rolls back the batch and reports
`deferred` with `reason: :writer_busy`. The next scheduled wake ranks the
current records again. Count removals credit their actual bytes before any
additional records are selected. Byte-only eviction skips empty content.
The actor leaves staged writes, deletes and coactivations for
their original writer. Uncommitted inserts can leave an overage until the next
flush and tick. The default actor sees only the public partition. To enforce
a private quota explicitly, use the complete matching local store and pass
its `agent_id:` and `identity:` to the runner.

A direct `enforce_quota` call can process the entire initial backlog. SQLite
releases the writer between batches and stops at a batch boundary on shutdown.
A failed quota write returns `success: false` and `reason: :persistence_failed`.
SQLite applies removals to the live store after commit. Cache writes retain
pending changes for retry. The shared SQL store writes through immediately.

Direct `Quota#enforce!(store)` callers remain responsible for flushing
local or cache changes. If a staged SQLite candidate becomes protected
before flush, the transaction rolls back with `WriteConflict`. Reconcile
the pending edits against a fresh store before retrying.

## Cache upgrade and rollback

Version 0.2.0 partitions fallback-cache keys by the agent's existing
`partition_id`. Old global cache keys cannot establish safe ownership and are
not automatically imported, read as a fallback, overwritten, or deleted.
Cache-only upgrades therefore start with an empty scoped cache and log a
warning when legacy global history is present. Preserve any required history
through controlled, ownership-verified recovery before adopting this release.
Agent-local database storage and its schema are unchanged.

An unpartitioned cache reader cannot read new scoped writes and can resurrect old global history. Use a forward fix or a
controlled cache purge/recovery with verified ownership. Avoid restoring stale
shared cache data after selective erasure. No dual-write compatibility mode
or automatic migration is provided.

## Development

Bundler installs the released `legion-data` gem from RubyGems for development and CI.

```bash
bundle install
mkdir -p tmp
bundle exec rspec --format json --out tmp/rspec_results.json --format progress --out tmp/rspec_progress.txt
bundle exec rubocop
```

## License

MIT
