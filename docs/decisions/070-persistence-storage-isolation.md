# ADR-070. Isolate domain persistence from Storage

**Status** Accepted for this change, 2026-12-29.

This decision amends [domain ownership](033-domain-persistence-ownership.md),
[neutral storage](058-neutral-storage-primitives.md) and
[failure translation](061-persistence-failure-contracts.md). It retains
[content identity](062-content-store-service.md) and the
[transaction and participation model](../architecture/r8-unit3.md).

## Context

The built-in record adapters selected concrete storage operations. Even an
Agent checking the availability of identity receipts needed a backend catalog
reader beyond the four operations in the backend interface. An adapter could
therefore fail at creation despite providing the required view.

## Dependency direction

Agent, MultiAgent and Workflow use Persistence for durable operations. This
rule includes their record adapters. Only Persistence interprets storage
primitives on their behalf. Composition still binds the backend and ContentStore
still uses Storage for content integrity. Storage has no dependency on these
consumers. Persistence has no dependency on any of the three domains or on
composition.

A module directly depends on an element it uses in its own logic or
independently chooses for its contract.
For example, calling a view's record selector requires Storage knowledge.
Passing the same view to a Persistence operation under the participation
contract is an indirect use. The adapter must work without inspecting the
view. In particular, `Transaction#participate` supplies a `Storage::View`
to the adapter's constructor. The adapter can pass it to `VersionedRecords`
without deciding how the view performs a write.

An invocation of a domain validator by Persistence is permitted because
Persistence determines when validation runs and the domain determines validity.

## Ownership

| Owner | Decision or guarantee |
|---|---|
| Domain operation | Which changes belong together, when to publish, how to reconcile uncertain results |
| Domain adapter | Record identity, logical fields, initial and expected revisions, encoding, activity and the meaning of conflicts |
| Persistence | A single transaction scope, version checks, owner exclusion, ordered history and failure translation |
| Storage | Atomic operations on records, streams and blobs, enforcing declared indexes, guards and conditions |
| PersistenceComposition | Driver and adapter selection, canonical resource registration and construction |

For example, the domain requests one active record per owner. Persistence
matches the exact constraint and collection. The domain decides whether to
report an Agent or Team busy error. Other unique failures remain conflicts.
For snapshots a missing update target invalidates an observed revision. For
ordinary execution updates that same absence remains a missing record.

## Abstraction and compatibility

Use a logical condition such as an expected revision or a page of one owner's
records. Each operation names its accepted parameters. Only Persistence can
choose a physical index, guard, condition or storage keyword. The supplied
validator runs in the same atomic scope as the write. The public transaction
participant signature and the identities of catalog entries remain stable.

- Composition selects the required catalog for Agent alone or for all stores.
  Its StorageSchema checks that catalog through one root view before binding
  any adapters. Storage verifies the kind and identity of each declaration.
- RecordSchema builds declarations and verifies optional registration during
  construction. Only confirmed absence disables receipts. A mismatched or
  unverifiable registration fails before Agent identity reservation.
  Registration stays fixed for the lifetime of the store.
- RecordCodec owns the common envelope and field checks. Each domain owns
  payload meaning and format versions.
- VersionedRecords and History bind conditional records and ordered streams to
  the supplied view. Domain adapters retain their existing participation scope.
- StorageBoundary translates known failures and preserves their causes. This
  includes the existing mapping of Storage transaction failures to
  Persistence::TransactionError. Unknown outcomes stay with the caller's
  reconciliation policy.

All these helpers are private. No driver migration, extra commit, replay or
new public API is required. The shared contract must remain usable without
loading an unrelated domain or starting an execution environment.

## Verification

Check Ruby and RBS dependencies for every domain subtree. Exercise access via
untyped handles separately. Compare successful writes, failed validation,
conflicts, rollback and lost acknowledgements. Check isolation in a fresh
process, use a backend exposing only its required operations, and test both
receipt configurations. Inspect module and group cycles separately. A passing
static check alone cannot establish who owns a decision.
