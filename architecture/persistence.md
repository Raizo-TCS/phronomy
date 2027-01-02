> **CURRENT explanatory architecture**
>
> This document describes the reconciled current Phronomy system. Normative
> architecture decisions remain in the [ADR index](../decisions/README.md);
> source/runtime behavior remains implementation reality and does not silently
> amend an ADR.

# Persistence, Durability, and Recovery

## 1. Durable boundary

Agent, MultiAgent and Workflow each include their own record implementation.
The nested `persistence/` directories separate code for reading and writing
records from execution decisions within each domain. They are internal parts
of the domain. Composition selects the concrete classes. Both the execution
logic and the record implementation can use shared Persistence guarantees.

For example, Workflow specifies the initial checkpoint revision. Saving and
reconciling a lost reply use the same successor rule in
`Persistence::VersionedRecords`. Workflow decides whether to finish or retain
responsibility for recovery. Agent and MultiAgent require existing roots and
executions, while a missing checkpoint or handoff can be a valid initial state.
The callers choose between required and optional reads. Each domain still
checks the identity and meaning of a decoded record.

`Phronomy::Persistence` owns domain-neutral atomic scopes over a `Storage::Backend`.
`Agent::Store` and `MultiAgent::Store` own domain operations and result queries.
Workflow consumes its checkpoint repository directly. These roles share a
coordinator when operations must commit together. Storage implementations do not
inherit a domain service. See [ADR-070](../decisions/070-persistence-storage-isolation.md)
for the current boundaries and [r8 unit 3](r8-unit3.md) for the original migration.

The `storage/` directory owns record carriers, portable errors, repository views,
and the Backend contract. `storage/backends/` owns physical storage implementations.
The `agent/persistence/`, `multi_agent/persistence/`, and `workflow/persistence/`
directories own their domain codecs and repositories. Agent and Team result
queries live with those domains. Domain adapters declare their logical record
requirements and pass the participation view to Persistence without inspecting
it. `persistence_composition/` assembles the repositories over one coordinator.

Within `persistence/`, RecordSchema builds the storage declarations and
RecordCodec validates envelopes and scalar fields. VersionedRecords and History
apply the requested conditions to records and ordered entries. For example,
the Agent adapter specifies the expected revision and journal position.
History checks both under one guard, and the adapter interprets a mismatch.

`content_store/` is a content management service over Storage.
Its Base shares text/JSON conversion with StoredContents and
the Persistence content facade. StoredContents generates content IDs, verifies
digest identity and uses the injected view's Blobs. Its StorageSchema belongs
to this service. Storage owns byte immutability, transactions and physical I/O.
The service and its schema live together; there is no `content_store/backends/`
directory or backend-selection API. See [ADR-062](../decisions/062-content-store-service.md).
Domain stores receive their record adapters from `PersistenceComposition` and
retain their observation-thread guards. The common Persistence does not select
domains, assemble repositories, or delegate domain result queries. Domain-only
record protocols bind to the exact scope when participating; there is no shared
all-domain repository facade.
See [ADR-032](../decisions/032-storage-backend-composition.md) and
[ADR-033](../decisions/033-domain-persistence-ownership.md).

`persistence/errors.rb` owns the shared domain-facing failure classes. Repository
boundaries translate five known Storage failure categories, including
transaction failures, retaining the original exception as `cause`. Upper domain state contradictions
use `Persistence::StateConflictError < Persistence::ConflictError`. Unknown and
commit-outcome-uncertain exceptions are not reclassified. Backend contracts never
depend on these upper errors. See [ADR-061](../decisions/061-persistence-failure-contracts.md)
and the [rescue-clause migration](../migrations/persistence-failure-contracts.md).

Shared value copying belongs to `Values::Immutable` in `values/`. Agent records,
Team records, Recovery classifications, and Persistence result views use this
internal helper without borrowing an Agent implementation. It copies and freezes
Hash, Array, and String trees; other values pass through unchanged. Its separate
canonical JSON check delegates to `CanonicalJSON`. Each domain codec and repository owns its record schema, key normalization,
identity, and revision validation. Moving this helper
does not change record formats, transaction ownership, or recovery guarantees.

| Repository | Durable authority |
|---|---|
| `contents` | Immutable content and manifests |
| `agents` | AgentRoot |
| `journals` | Append-only Agent journal |
| `executions` | AgentExecution and owned child coordination |
| Workflow checkpoint repository | Workflow snapshots |
| `handoff_states` | Active responsibility and exact Target reservation |
| `teams` | TeamRoot |
| `team_executions` | Team tasks, assignments and outcomes |

Persistence stores defined durable logical state. It is not serialization of the
currently running Runtime object graph.

Detailed custom-backend method/codec contracts belong in
[Persistence backends](../persistence-backends.md).

Normative durability vocabulary is
[ADR-018](../decisions/018-durability-guarantees-and-failure-model.md).

## 2. Durable versus Runtime-only state

Durable examples include AgentRoot, Journal records, AgentExecution records,
content/Manifest references, and durable Workflow snapshots.

Runtime-only examples include FSMSession objects/IDs, AgentInvocation objects,
AsyncResult instances/callbacks, EventLoop entries, Runtime admission entries, and
in-flight Provider/Tool operation objects.

Runtime/process loss removes Runtime-only objects but does not imply confirmed
durable state was lost.

## 3. Agent live ownership

After create/load, one live Agent instance owns current mutable logical Agent
state for that `agent_id` within one Runtime/process.

During execution, EventLoop is the single writer of Phronomy-managed live Agent
execution state.

```text
EventLoop authoritative snapshot
  -> OffloadPool command
  -> Persistence transaction
  -> immutable operation-specific result
  -> EventLoop authority validation
  -> live apply
```

See
[ADR-024](../decisions/024-event-loop-single-writer-agent-runtime.md).

## 4. Durable transitions and conflicts

Defined semantic durable transitions are atomic according to the Persistence
transaction contract and conforming backend.

Revision/watermark/CAS checks reject stale durable transitions with
`Persistence::ConflictError` rather than silently merging/reloading competing
state.

Conflict detection is not competing-execution exclusion and cannot undo an
external side effect already performed.

## 5. Agent and Workflow admission

Within one Runtime/process, Agent admission prevents prohibited competing
top-level execution for one logical Agent owner.

The canonical logical/durable Workflow identity is `workflow_instance_id`, which
is separate from one Runtime `fsm_session_id`.

Workflow same-process admission is acquired before durable hydration and retained
through the authoritative terminal/halted save barrier. The caller-facing AsyncResult
settles after that authoritative durable barrier.

See
[ADR-025](../decisions/025-process-local-agent-ownership-and-runtime-admission.md),
[ADR-020](../decisions/020-canonical-workflow-instance-identity.md), and
[ADR-026](../decisions/026-workflow-runtime-admission-and-durable-terminal-barrier.md).

## 6. Cross-process guarantee

Cross-process competing-execution exclusion is conditional.

A multi-process deployment must provide stable routing/partitioning by logical
identity or another coordination mechanism that establishes exclusive authority.
Persistence CAS/revision checks alone detect stale commits; they do not prevent
duplicate semantic execution from starting.

Phronomy does not claim arbitrary external exactly-once side effects.

## 7. Durable codec

Durable backend exchange uses immutable
`Phronomy::Storage::DurableRecord` values with:

```text
record_type
format_version
payload
```

`format_version` is a durable representation version, not Agent definition
version, Workflow identity, or Runtime incarnation identity.

Payloads follow the canonical durable value/codec contract. A backend may use its
own physical storage representation but must return an equivalent logical
DurableRecord.

## 8. Recovery model

Recovery reconstructs logical state from confirmed durable evidence; it does not
restore the old Runtime object graph.

The shared Recovery vocabulary classifies unfinished work as:

```text
resumable
reconcilable
resolution_required
```

Where outcome is uncertain, Phronomy does not infer "not performed" merely from
connection/process failure and does not blindly re-dispatch an external
operation.

Application resolution, when required, records one of:

```text
succeeded
failed
not_performed
```

before dependent continuation may proceed.

Agent Recovery is integrated into supported `Agent.load` lifecycle semantics.

## 9. Manifest authority during Recovery

A finalized historical `LLMInputManifest` is reused for the Provider input it
represents. Recovery does not rerun historical ContextPolicy code to reconstruct
that finalized input.

## 10. External-effect boundary

External Provider/Tool/Application effects are outside the ordinary Phronomy
Persistence transaction boundary (`X0` in ADR-018).

Therefore:

- durable-transition atomicity is not external-effect atomicity;
- semantic IDs alone do not prevent duplicate external effects;
- retry eligibility depends on outcome certainty plus operation-specific
  idempotency/reconciliation contracts; and
- arbitrary exactly-once external side-effect execution is not an unconditional
  Phronomy guarantee.

## 11. Reference backend details are not architecture

InMemory implementation mechanisms do not become requirements for external
backends unless the Backend SPI states the corresponding semantic property.

## Durable semantic coordination extension

ADR-031 extends the single transaction domain to `handoff_states`, `teams` and
`team_executions`, alongside the existing five repositories. Current root and
transaction views require all eight. Explicit identity/revision/admission metadata
remains separate from opaque DurableRecord payloads. See the normative
[backend contract](../persistence-backends.md) and
[recovery clarifications](../design/durable-semantic-coordination/RECOVERY_CONTRACT_CLARIFICATIONS.md).
