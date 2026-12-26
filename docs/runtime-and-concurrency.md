# Runtime and concurrency

Phronomy uses an **EventLoop / FSMSession first** architecture for framework
lifecycle coordination. `FSMSession` represents explicit lifecycle state and
events. `Phronomy::AsyncResult` is the common caller-facing completion handle, not an
execution backend. Synchronous work that must stay off EventLoop is isolated in
the bounded `OffloadPool`.

For the design rationale, see [ADR-010](decisions/010-cooperative-first-concurrency.md).
Durable-state ownership is defined by
[ADR-014](decisions/014-unified-persistence-durable-state.md), with live Agent
Runtime execution-state ownership refined by
[ADR-024](decisions/024-event-loop-single-writer-agent-runtime.md) and process-local
Agent identity/admission ownership defined by
[ADR-025](decisions/025-process-local-agent-ownership-and-runtime-admission.md).
Canonical Workflow instance identity is defined by
[ADR-020](decisions/020-canonical-workflow-instance-identity.md).
Concrete FSMSession incarnation identity and session-local Runtime routing are
defined by [ADR-023](decisions/023-fsm-session-incarnation-identity-and-routing.md).
Same-process Workflow admission ownership and durable terminal-barrier ordering
are defined by
[ADR-026](decisions/026-workflow-runtime-admission-and-durable-terminal-barrier.md).

## Runtime model

| Runtime-retained component | Implementation owner and responsibility |
|---|---|
| Shutdown participants | Feature-owned registries: Agent identity, Team identity, and MultiAgent synchronous-call admission |
| EventLoop | Engine dispatcher thread, FSMSessions and registered feature receivers |
| Execution receivers | Agent/Workflow own execution admission, state and idle policies; mutations run on EventLoop |
| OffloadPool and named pools | Engine bounded workers and private physical-operation records |
| Timers | Engine EventLoop-driven scheduling |

Runtime retains participants through a generic lifecycle protocol; it does not
construct Agent or Team identity registries. Each feature registers its own
instance. See [ADR-041](decisions/041-feature-owned-identity-registries.md).

The framework does not allocate one operating-system Thread per logical
Agent/Workflow/Tool lifecycle. Logical waits remain explicit states plus later
EventLoop events.

## Feature execution receivers

[ADR-042](decisions/042-feature-owned-execution-state.md) separates implementation
ownership from the single-writer execution context. Agent and Workflow create
`Agent::ExecutionRegistry` and `WorkflowExecutionRegistry` respectively; Engine
retains registered receivers without selecting concrete feature types.

Receiver registration and new request admission close before idle checks.
Already queued requests, pending durable operations and supervised physical
work are counted until their feature continuation settles. Worker callbacks
only enqueue results. Workflow instance routing and generic FSM enqueue share
one lock. After a clean join, receiver cleanup invalidates retained state;
a failing receiver makes Runtime cleanup incomplete. Dispatcher failure instead
notifies receivers on the failing loop thread with the original error.

After the final timer pass, the dispatcher checks whether management recorded
a join timeout. If the timeout occurred during a callback, the dispatcher lets it finish,
settles abandoned work and notifies each receiver once with
`RuntimeShutdownError`. It never interrupts the running callback.

If the dispatcher already handed notification to management when the join
timed out, call `runtime.reconcile_shutdown` after the thread exits. That call
delivers the outstanding notification once. An earlier call while the thread
is alive leaves it pending. The original `:cancel_timeout` report stays
incomplete. A delivered notification alone does not prove that the Runtime
has released all resources or that a suspended execution has finished.

## Live state and durable state

A live Agent or Workflow owns its current logical state. `Persistence` is the
last committed durable representation and recovery source; it is not reloaded at
every semantic boundary.

For active Agents, **EventLoop is the single writer of Phronomy-managed live
execution state**. `Agent::ExecutionRegistry` owns the process-local directory keyed by
canonical `execution_id`. Each directory value is immutable and is replaced on
EventLoop when the current AgentExecution, RuntimeProjection, AgentInvocation, or
owning FSMSession changes. The former mutex-protected
`AgentExecutionActivation` / `ActivationRegistry` model is removed.

`AgentInvocation` is the FSM-local mutable context and holds uncommitted Provider
outcomes, Tool/runtime events, active Provider-call provenance, and callback
failure state. These fields are advanced only by EventLoop-driven FSMSession
handling; workers do not receive AgentInvocation as a mutable state authority.

Mutable Agent/Execution/Journal state is not automatically reloaded before every
LLM or Tool step. Durable writes use optimistic revision/position guardrails; an
external writer that advances the durable base causes
`Storage::ConflictError` rather than automatic reload or merge.

For Workflows, the current `WorkflowContext` and FSMSession own the active
logical state. A durable Workflow hydrates once at invocation/resume and saves at
the halted/terminal boundary.

Content-addressed `Persistence#contents` values are immutable. Fetching a known
content reference is value materialization rather than mutable state refresh.

## Process-local Agent identity ownership and admission

`agent_id` identifies one logical Agent, not a reusable lookup key for independent
mutable objects. One Runtime therefore publishes at most one mutable live Agent
instance for a given `agent_id`. The Agent-owned registry, strongly retained by
Runtime, is an authority, not a cache, and reserves the identity before
create/load materialization.

The application-facing identity operations are distinct:

```text
new / create
  create a new Agent; existing live or durable identity is an error

load(agent_id, persistence:)
  live -> exact same Ruby object, with no Persistence reload
  durable-only -> hydrate and publish once
  missing -> Storage::NotFoundError

get(agent_id)
  live Runtime lookup only; missing -> nil
```

A live Agent is strongly owned for the Runtime lifetime even while idle and
across sequential Executions. Execution completion does not evict it. Clean
Runtime shutdown detaches old Agent objects so they cannot remain mutable beside
a later Runtime owner. `purge!` is the explicit earlier destruction boundary: it
invalidates the old object, deletes durable state, releases the process-local
identity, and allows a later new Agent to reuse the textual ID.

Ownership release must also follow accepted state updates. The Agent-owned
registry includes accepted synchronous state-operation leases in its shutdown
wait; Runtime does not inspect Agent methods or storage revisions. A synchronous
facade waiting for an asynchronous execution is governed by that execution's
existing admission and shutdown rules, not treated as a synchronous state write.

For example, if `add_knowledge` is waiting for Persistence when shutdown starts,
the update must finish before a clean reset can expose a replacement Agent.
An exhausted shutdown budget leaves cleanup incomplete and retains the default
Runtime. New mutations remain rejected during draining; immutable local reads
remain available under their existing read-only admission rule.

If a caller leaves a create or purge operation while the commit outcome is
unknown, the original registry keeps the identity in recovery-required state.
This includes exceptions and nonlocal exits. If the original outer Store
transaction confirmed its commit before its reply was lost, the original create
or purge can finish using that confirmation. Create publishes its original
Agent and the journal returned by that transaction. An interrupted constructor
that cannot finish leaves the confirmed root available for ordinary load. A
confirmed purge invalidates the old Agent even if its caller left.
Only the original outer Store transaction can supply this confirmation.
A provisional savepoint result cannot settle a lost reply. A load interrupted during its
initial reads releases the reservation and may be retried. Once a recovery
installation may have reached the dispatcher, an interrupted load keeps the
identity reserved. An explicit dispatch refusal releases it. Quarantine is a
local fact about ownership and cannot establish whether the database committed. An original receiver that
rejects admission or rolls back the exact installation before dispatching a
continuation acknowledges its rejection. A waiting load raises the original
error and releases that construction for another explicit load. A failed or
missing rollback acknowledgement keeps the original identity reserved.

Stores that register the optional Agent identity receipt resource can also
recover when the backend itself loses the commit reply. Create and purge save
the latest operation ID in the same transaction as the root change. A key
guard orders a fresh read after earlier changes even when the root and receipt
are both absent. A matching receipt and root establish commit. A matching
captured pre-state establishes rollback. A failed read keeps the reservation.
When a different operation has superseded the original receipt, explicit
reconciliation can report `:superseded` and retire the old reservation;
this result does not assign a commit outcome to the superseded operation.
After a failed first read, the same Agent class can call
`reconcile_identity(agent_id, persistence:)` on the original Store and running
Runtime. A confirmed abandoned create can then use ordinary `load`.

The resource holds one control record per Agent ID, including purged IDs.
It holds an operation ID and kind, with no transcript, input or output.
Enable the resource only after all writers for the Store can update it.
The built-in memory Store registers it by default. Existing Storage drivers
can keep using the required catalog until they support the optional resource
and its key guard. Process loss and stopped Runtime management use their own
recovery contracts.

Live Agent ownership and top-level Execution admission are separate lifetimes.
For one live Agent, `Agent::ExecutionRegistry` admits at most one nonterminal
top-level Execution on EventLoop.
Admission is acquired **before** the initial Offload/Persistence operation:

```text
invoke
  -> EventLoop Agent admission
  -> Offload/Persistence executions.create_active
  -> EventLoop live execution state
```

`preparing`, `active`, and `suspended` all retain the slot. A competing request is
rejected with `AgentBusyError`; core does not promise automatic queueing. A
known-successful durable terminal transition releases the slot. A known
pre-durable failure may release it; an uncertain durable outcome remains
fail-closed/recovery-required.

`Persistence#executions.create_active`, optimistic revision, Journal position, and
watermark checks remain required durable defenses. They do not become the
primary same-process live ownership/admission mechanism and do not provide
cross-process exclusion.

## EventLoop single-writer and Offload result application

Persistence repositories are synchronous, so durable work must remain off the
EventLoop thread. The ownership rule is therefore not "run everything on
EventLoop". It is:

```text
EventLoop
  capture operation-specific immutable state
      ↓
OffloadPool
  blocking I/O / CPU / operation-local calculation
  durable commit
      ↓ operation-specific result
EventLoop
  validate current authority
  apply committed result to live state
```

Agent initial preparation, follow-up Manifest preparation, approval resume, and
terminal commit use distinct command/result values. An Offload worker may commit
Persistence but does not update the live Agent root, Journal view, current
AgentExecution, RuntimeProjection, AgentInvocation runtime queues, or EventLoop
execution directory.

Completion callbacks are lightweight bridges that enqueue the result back to the
EventLoop. If EventLoop no longer accepts the result, the callback does not fall
back to direct live mutation.

Retained native parent dispatch follows the same split: the native coordinator
supplies opaque captured persistence effects and current child authority; the
Agent owns continuation identity and live application. A known committed parent
barrier does not bypass a fresh child-authority check. Ordered persistence guards
end before external Provider or Tool work; authoritative settled readback and the
original-owner admission protocol remain required. See the
[native parent dispatch contract](architecture/native-parent-dispatch-recovery.md).

For example, after losing a parent child-reservation save response, recovery may
retry the exact captured content, hold and execution records. It does not run the
participant's commit decision again or start the child while a conflicting child
execution is active.

Retained [native final/wait recovery](architecture/native-parent-outcome-recovery.md)
uses the same worker/EventLoop ownership split. A confirmed wait releases its
save-recovery custody without claiming the Agent job finished; a recovered own
approval wait retains its exact request and cancellation binding. The original
failed observation stays closed. Existing approval recovery separately checks
fresh native child authority before applying a captured decision, and admits no
new decision merely because a wait was saved.

For example, recovery can publish the parent's saved publishing approval request
after its old listener has closed. The caller uses the request from the new
receipt with existing `approve_async`; the old listener is not replayed.

## Provider Call result authority

Provider Call identity is purpose-specific semantic provenance. EventLoop
allocates `llm_call_id` before transport begins and binds it to the Manifest used
for that call.

Provider completion and streaming chunks return through the owning FSMSession's
EventSink and carry the `llm_call_id`. A result is applicable only when:

- it still targets the current FSMSession incarnation;
- the FSM is in the state that accepts that result; and
- the AgentInvocation still owns the same active `llm_call_id`.

A callback to an old FSMSession incarnation is dropped by session-local routing.
A result with a stale `llm_call_id` is consumed without advancing the current
FSM. Phronomy does not add a generic generation/correlation token as another
result authority.

Tool operations follow the same ownership direction. `tool_invocation_id` is the
semantic Tool-operation identity, while FSMSession ID is Runtime routing identity.
Tool authorization captures Agent identity and Tool description data as values on
EventLoop before offload. The authorization worker receives no live Agent, Tool, or
ToolInvocation reference. Application-owned approval/facts/requirement callables
are explicitly classified behavior handles and receive a value-only
`ApprovalEvaluationRequest`.

Hash, Array, and String authorization command data is recursively copied/frozen.
Phronomy-managed live domain objects are rejected from that value data. A complete
value-type/serialization contract for arbitrary Application-owned opaque objects is
deferred; such objects remain Application-owned and must be worker-safe.

Live framework objects share the internal `ManagedObject` marker.
`Tool::Authorization` checks it when preparing worker input.
Frozen marked values and subclasses remain restricted. Hash keys and
values, nested Arrays and behavior handles are all
checked. The marker does not inspect opaque application fields or closure
captures and is not a general restriction on every OffloadPool command.
See [ADR-045](decisions/045-worker-input-restriction-ownership.md).

Worker authorization/execution outcomes return as values carrying
`tool_invocation_id`; the Tool FSMSession consumes a mismatched semantic result
without advancing its current state.

## Tool approval display

A Tool chooses which arguments and derived facts a person may see. Agent asks
the Tool for both when it builds a new `ToolApprovalRequest` item and takes a
snapshot of the result. Approval policy and Tool execution use their own inputs.

For example, a Tool can declare `redact_params :token`. The default
`Tool::Base#approval_display(arguments:, facts:)` masks `token` in the
argument display and masks string values in facts. A numeric fact such as
`recipient_count: 3` can still be shown. Use fixed fact names and choose
aggregates that are appropriate to disclose.

If `redact_params :auth` covers `auth: {pin: 627018}`, the default also
masks a fact such as `echo: 627018`. It checks JSON values copied from inside
sensitive hashes and arrays. A matching fact key causes that entry to be
omitted. The declared
argument's own hash keys are treated as field names. If those names are
themselves confidential, keep them out of fact keys. Equality also masks
unrelated facts with the same value. The Tool author chooses which computed
values may be shown. For example, an arithmetic transformation of a PIN can
still disclose it even if the result differs from the original. Override
`approval_display` to explicitly select safe fields when publishing such facts.

To customize both fields, return a Hash with the symbol keys `:arguments` and
`:facts`, each holding a displayable Hash. The hook runs on EventLoop while
Agent prepares the approval. Build the result from the supplied values without
blocking or performing I/O. A wrapper can forward the operation to its
underlying Tool. If a Tool omits the operation, the item contains an
empty Hash for each field. Existing saved approval items retain the display
data recorded when they were created.

## Approval suspension and live owner lookup

Approval suspension retains the same process-local Agent and AgentInvocation but
has no active owning FSMSession until resume. EventLoop retains the suspended
execution entry.

`Agent::Base.live_for_execution(execution_id)` resolves a read-only Runtime owner
view and returns the existing Agent instance. `agent.approve_async(...)` routes to
the same live coordinator. Neither operation reloads a replacement Agent or
Execution from Persistence.

A resume performs its durable approval transition through OffloadPool, applies
the result on EventLoop, and then builds a **fresh** FSMSession incarnation.
If the process-local owner no longer exists, durable continuation reconstruction
is not implied; `ExecutionRehydrationRequiredError` is raised.

## Workflow identities, admission, and durable terminal barrier

Workflow runtime keeps identity and coordination responsibilities separate:

```text
session_id
  application session/correlation metadata

workflow_instance_id
  logical/durable Workflow identity and Persistence#workflow_states key

admission owner token
  opaque process-local Runtime coordination capability

fsm_session_id
  one concrete Runtime FSMSession routing identity
```

EventLoop acquires the `workflow_instance_id` admission with a fresh opaque owner
token **before** `workflow_states.load(workflow_instance_id)` is submitted. The
token is not a domain identity and is never an Event target. After durable
hydration, EventLoop constructs the concrete FSMSession and binds its fresh
`fsm_session_id` to the existing admission for `Workflow#signal` routing.

```text
admit workflow_instance_id with owner token
    ↓
Offload workflow_states.load
    ↓
EventLoop hydrate / create FSMSession
    ↓
bind fsm_session_id for routing
```

A durable Workflow also keeps terminal persistence inside the FSMSession
lifecycle. Logical halt/completion first enters a private
`persisting_terminal` lifecycle condition; the FSMSession remains nonterminal
while WorkflowRunner saves the terminal snapshot through OffloadPool. Only a
known-successful save result returned to that same FSMSession permits
`HALTED`/`COMPLETED`, admission release, and caller AsyncResult settlement.

```text
RUNNING
    ↓ logical halt/completion
PERSISTING_TERMINAL
    ├─ known success  -> HALTED / COMPLETED -> release
    ├─ known failure  -> ERROR -> release
    └─ outcome unknown -> RECOVERY_REQUIRED (fail closed)
```

The FSMSession does not know whether Persistence is local, remote, SQL, HTTP, or
networked. The Workflow persistence operation normalizes the result into
`success`, `known_failure`, or `outcome_unknown`. Only known success crosses the
durable barrier. If the backend/storage error does not establish non-commit,
Phronomy treats the terminal outcome as uncertain rather than guessing.

`recovery_required` prevents a fresh same-Workflow execution segment from being
admitted, but ACS-13 does not claim restart-safe reconciliation; that remains
ACS-15 work. The admission map itself is process-local. Cross-process duplicate
execution requires the later coordination/fencing work; optimistic revisions
remain durable conflict defense rather than distributed ownership.

## Tool execution modes

Agent owns Tool authorization, admission and logical result handling.
The Tool decides how to execute. For a standard offloaded call, it yields
the work to a block that submits it through the Agent's original execution
environment. A full queue produces `BackpressureError` without waiting or
retrying. Accepted work can wait in the queue for a worker.

Cooperative Tools execute inline. Custom `call_async` implementations keep
the public Tool protocol and their own execution mechanism. External
submitters supplied to `Tool::Operation.call_async` still receive `on_full:`.
See [ADR-068](decisions/068-agent-tool-child-progress-and-tool-operation.md).

Agent uses ordinary `RubyLLM::Chat` for both complete and streaming Provider
calls. The `before_tool_call` callback takes the complete assistant Tool-call
batch before RubyLLM executes the first Tool body. `AgentInvocation` then owns
authorization, dispatch, approval suspension and result collection. Offloaded
Tools can overlap within Runtime capacity; short cooperative Tools run according
to their existing execution contract.

On successful batch completion, Agent records one Tool result per call ID in
request order and includes the whole exchange in the next Provider request.
Worker completion order does not split the conversation or trigger a partial
Provider continuation. Failure, cancellation and approval keep their existing
Agent lifecycle semantics.

There is no separate Chat execution path or `parallel_tool_execution` switch.
The removed internal `MultiAgent::ParallelToolChat` class is not replaced by an
alias. See the [Chat migration guide](migrations/parallel-tool-chat-removal.md)
for application configuration and existing stored model-config records.

Phronomy exposes two execution modes for capabilities:

- `:cooperative` — short EventLoop-safe work, or specialized asynchronous work
  that starts another Phronomy lifecycle and returns an AsyncResult immediately;
- `:offloaded` — synchronous work that must not run to completion on EventLoop.

Both paths return `Phronomy::AsyncResult`. The execution mechanism differs; the
completion abstraction does not.

Phronomy does not classify application work into framework-level I/O/CPU/process
execution modes. Workload classification and capacity planning belong to the
application.

## Logical waiting versus offload

Do not offload a logical wait merely to make it asynchronous.

Prohibited shape:

```text
OffloadPool worker
  → child_agent.invoke_async
  → wait_result
```

Correct shape:

```text
parent FSMSession
  → start child lifecycle
  → return immediately
  → child AsyncResult settles
  → post parent EventLoop event
```

This distinction prevents worker-slot starvation when many logical lifecycles are
waiting at the same time.

## Persistence I/O boundary

`Persistence` repositories expose synchronous operations. Framework lifecycle
code must not perform potentially blocking durable reads/writes on EventLoop.
Agent preparation/commit and Workflow hydrate/save operations are submitted to
`OffloadPool`; completion continues through explicit EventLoop events.

A durable barrier may pause one logical lifecycle without blocking EventLoop.
Persistence does not implement async repository variants and must not depend on
EventLoop, FSMSession, AsyncResult settlement internals, or private OffloadPool operation
records.

## Sync versus async application APIs

| Calling context | Recommended approach |
|---|---|
| Top-level application code | `agent.invoke(...)` when blocking the caller is acceptable |
| Top-level explicit async | `task = agent.invoke_async(...)`; optionally `task.wait_result` outside EventLoop |
| Workflow entry/transition action | Start async work and continue through `Workflow#signal` |
| EventLoop callback | Never block waiting for an AsyncResult that requires EventLoop progress |
| Top-level streaming | `agent.stream(...)` |
| Non-blocking streaming | `agent.stream_async(...)` |
| Approval from EventLoop callback | Resolve with `live_for_execution`, call `agent.approve_async(...)`, and return immediately |

On the EventLoop thread, `Invocation.run` or `Invocation.compose` raises `Phronomy::EventLoopReentrancyError`
before starting any work, even for empty input. Use the matching asynchronous entry point there.
`AsyncResult#wait_result` raises the same error for any pending result, even with
`timeout: 0`. A settled result returns its value or raises its original error.

## AsyncResult

`Phronomy::AsyncResult` is thread-free. It represents one terminal result:

- completed value;
- failure;
- cancellation.

AsyncResult is the common completion abstraction for logical EventLoop/FSMSession
lifecycles and OffloadPool-backed synchronous work.

`AsyncResult#wait_result(timeout:)` is a bridge for external synchronous callers. Its
timeout is waiter-local: it does not settle/cancel the AsyncResult or alter OffloadPool
abandonment state.

`AsyncResult#on_complete` registers an independent notification callback. Callback
execution thread is not guaranteed. A callback may be delivered by an OffloadPool
worker, a timer/cancellation caller, an EventLoop-related control path, or the
thread that registers after settlement. Callbacks must therefore be thread-safe
and should complete quickly. Framework lifecycle code normally converts worker
completion into an explicit EventLoop event before applying live state.

If an `on_complete`, `on_cancel`, or internal `on_physical_complete` observer raises
a `StandardError`, Execution reports the notification kind and the exception.
The default reporter uses the logger configured at delivery time. A failure
in the observer or reporter does not change the settled state or prevent
delivery to the remaining observers.

`AsyncResult#map` is application-level composition. A transformation exception settles
the mapped AsyncResult as failed.

`flat_map` connects a returned AsyncResult's completion, while `all_settled`
observes an input-order list of results. `Invocation.compose_async` starts and joins
JOBs under whole-execution controls. See [Result composition and Execution](async-composition.md)
for the complete contracts, ownership boundaries and development-release migration.

Framework components own AsyncResult settlement. Application code should not use
`AsyncResult#complete`, `AsyncResult#fail`, or `AsyncResult#cancel!` as operation-control APIs. Request
operation-wide cancellation through the `CancellationToken` accepted by the API
that created the AsyncResult. AsyncResult settlement never propagates backwards to cancel a
shared CancellationToken.

### Settled AsyncResult factories

`AsyncResult.completed(value)` and `AsyncResult.failed(error)` create results that are already
settled. They are useful when application code has a result or an error in hand
and needs to present it through the same `AsyncResult` contract as a lifecycle-backed
completion:

```ruby
# Already-computed value — no execution started.
task = Phronomy::AsyncResult.completed("cached result")

# Known failure — no execution started.
task = Phronomy::AsyncResult.failed(StandardError.new("precondition not met"))
```

Settled results satisfy `AsyncResult#wait_result`, `AsyncResult#on_complete`, and `AsyncResult#map` with
the same contract as a normally-completed AsyncResult.

## Blocking

Use `Invocation.run` from a host thread to submit work and wait. Use
`Invocation.run_async` to obtain a handle immediately. For batches and short
asynchronous starters, see [Invocation](async-composition.md).

`Phronomy::Invocation.run_async(&block)` submits a synchronous block to the
existing default Runtime OffloadPool and returns an `AsyncResult`. It is the public
application entry point for one-off synchronous work that should not block the
caller:

```ruby
task = Phronomy::Invocation.run_async { expensive_io_call }
result = task.wait_result
```

The optional `invocation_context:` connects this operation to an Execution
scope or an existing invocation context. Context controls and the optional
individual `cancellation_token:` both apply, without reverse cancellation of
shared controls. The application chooses when synchronous work needs OffloadPool.

The method uses the existing bounded OffloadPool. It does not create a new thread
or scheduler. Capacity and backpressure semantics are inherited from the pool
configuration (`offload_pool_size` / `offload_queue_size`).

For a single job, `Invocation.run_async` uses non-waiting admission and can
be called from within the EventLoop thread. Admission `StandardError` failures (for
example `BackpressureError` when the queue is full) are caught and returned as a
failed `AsyncResult`. Accepted work retains the pool's original `AsyncResult` unchanged.
For a batch, each job has its own admission result and the parent returns
ordered outcomes. On EventLoop, use `AsyncResult#on_complete` to continue.

## OffloadPool

`OffloadPool` is a bounded worker pool for synchronous work that must not execute
on EventLoop.

Its guarantees include:

- bounded worker count;
- bounded queue depth;
- queue backpressure;
- operation-wide submit timeout/cancellation settlement;
- abandoned-worker accounting;
- runtime metrics;
- shutdown/drain behavior.

`OffloadPool#submit` returns a `Phronomy::AsyncResult`. OffloadPool does not expose its
execution record as a caller-facing future/promise. Its private `Operation` owns:

- the submitted block;
- queue submission/start timing;
- worker-start linearization;
- submit timeout/cancellation flags;
- abandoned state;
- cancellation callback lifecycle;
- metrics state needed by the pool.

This separation keeps execution details private while allowing every asynchronous
Phronomy API to expose the same AsyncResult completion contract.

### EventLoop queue admission

Framework-owned EventLoop-origin submissions must not wait for a free worker
queue slot. They use non-blocking admission (`on_full: :raise`) and route
`BackpressureError` through the ordinary FSM/AsyncResult completion path.

Any internal `OffloadPool#submit` call that requests waiting admission
(`on_full: :wait` or `:timeout`) is **rejected before the Operation is created**
when the caller is on the EventLoop thread. The rejection raises
`Phronomy::EventLoopReentrancyError` directly; it does not create an Operation,
timer, cancellation subscription, or AsyncResult. The public `Phronomy::Invocation.run_async`
always uses `on_full: :raise` and therefore does not trigger this guard; it converts
admission `StandardError` (such as `BackpressureError`) into a failed `AsyncResult` at the
public-API layer.

External management threads may choose a blocking admission policy when blocking
the caller is acceptable.

## Submit timeout and cancellation

Submit-time timeout and submit cancellation settle the caller-facing AsyncResult. They
do **not** asynchronously interrupt an already-running synchronous worker.

### Before worker start

If timeout/cancellation wins before execution starts:

- the AsyncResult settles (`TimeoutError` failure or cancellation);
- the submitted block does not run;
- the private Operation is not counted as abandoned.

### After worker start

If timeout/cancellation wins after execution starts:

- the AsyncResult settles immediately;
- the private Operation is marked abandoned;
- the worker continues until its synchronous call returns;
- the eventual worker result is discarded.

Phronomy does not use `Thread#raise` to inject an exception into the worker.
Application/library code that needs hard or transport-level deadlines should use
its native timeout or an appropriate future process-isolation mechanism.

### CancellationToken deadlines

`CancellationToken.timeout_after(seconds)` uses a monotonic deadline. Components
requiring callback delivery promote the deadline to explicit `cancel!` through
the Runtime timer queue. OffloadPool does this for its submit cancellation token.

A CancellationToken may be shared by multiple operations. For that reason,
settling or cancelling one AsyncResult does not cancel the token in the reverse
direction.

## Native async boundary

A genuine native-async driver that does not create a Phronomy-owned OS Thread and
does not block EventLoop need not consume an OffloadPool worker. If Phronomy
formally exposes such an extension point, it must adapt completion to
`Phronomy::AsyncResult` rather than exposing a provider-specific future or a private
Runtime type.

The current Persistence, VectorStore, Embeddings, and LLM call-extension
contracts are synchronous at the external implementation boundary where
applicable. Phronomy owns the OffloadPool wrapper for synchronous work. The
current VectorStore async methods are framework convenience methods, not a
native-async backend SPI.

## Abandoned-worker metrics

Two metrics answer different operational questions:

- `offload_pool_abandoned_total` — cumulative count of operations that became
  abandoned after worker execution had started;
- `offload_pool_abandoned_active` — current number of abandoned operations whose
  synchronous workers still occupy pool capacity.

The abandonment state belongs to the private OffloadPool Operation, not to AsyncResult.
AsyncResult reports only caller-facing settlement.

## EventLoop metrics

`Phronomy::Metrics.snapshot` also reports EventLoop queue depth and lag values.

Metrics and Diagnostics only observe resources already owned by the default
Runtime. Calling `Metrics.snapshot`, `Diagnostics.snapshot` or `Diagnostics.dump`
does not initialize a Runtime, pool, EventLoop or timer. Missing resources report
zero values, including `offload_pool_size: 0` when no default pool exists. Once a
pool exists, this field remains its configured capacity, not a live-worker count.
Named pools are not aggregated into the default-pool metrics.

Retained resources remain observable during and after shutdown, including
incomplete cleanup. Observation does not reopen admission or change a shutdown
result. After the default Runtime is reset, missing resources again report zero;
the next snapshot uses any newly initialized default Runtime. Counters are sampled
independently and do not constitute an atomic cross-resource snapshot.
Use these to distinguish worker saturation from EventLoop backlog/latency.

## Shutdown

Pool creation and registration close atomically before the shutdown resource set
is captured. Accepted continuations can still acquire resources during Runtime's
draining phase. Once resource shutdown begins, all pools close admission before
any pool waits for its workers.

The stop-phase monotonic deadline is shared by EventLoop and every pool join.
A join timeout does not stop a synchronous worker. Runtime reports incomplete
cleanup while any worker remains, even if that worker's AsyncResult has already
been cancelled or timed out. It does not forcefully interrupt worker threads.
See [R8 unit19](architecture/r8-unit19.md) and its
[migration notes](migrations/r8-unit19.md) for the shutdown budget and result rules.

`Runtime#shutdown` is terminal for that Runtime. During the drain phase it waits
for registered owners and pending timer notifications. During the stop phase it
closes pool admission and waits for workers while EventLoop continues delivering
existing deadlines. It then stops EventLoop and closes the timer service. Timer
callbacks continue to run on EventLoop, not on the shutdown caller's thread.

For example, a blocking operation with a 50 ms timeout that takes 200 ms still
reports `TimeoutError` when shutdown begins immediately after submission, if the
shutdown budget permits that deadline to be delivered. The worker is allowed to
finish physically. A queued operation whose timeout settles before it starts is
skipped, just as during ordinary operation. Standalone fan-out deadlines also
remain active even when their pending results do not occupy a pool worker.

Complete cleanup requires accepted timer notifications to finish or be removed
by their owners before the timer service closes. If the finite shutdown budget
expires while notifications remain, Runtime reports incomplete cleanup even
when no worker thread remains. It does not fire future callbacks early or create
a background timer service to preserve deadlines after shutdown returns.

For example, a notification scheduled far beyond both shutdown phases is not
executed early merely to empty the timer queue. Discarding that notification at
closure makes `cleanup_complete?` false and prevents default Runtime replacement.
Once shutdown returns incomplete, future deadline delivery is not guaranteed;
the application must not treat that result as completed work or a safe handoff.
Repeated shutdown retains the original result rather than silently upgrading it.

An external management thread can call `runtime.reconcile_shutdown` on the
original Runtime after shutdown returns. For example, an admitted MultiAgent
call can miss the shutdown deadline and later release its original admission.
Until that release, `report.participant_states` identifies the pending
participant by its registration key. A later check can finish the deferred
finalizers. Every report retains the original result in `original_shutdown`.

```ruby
original = runtime.shutdown(timeout: 0)
report = runtime.reconcile_shutdown
report.original_shutdown.equal?(original)  # true, including after late cleanup
report.cleanup_complete?                   # observed cleanup of this Runtime
report.blockers                            # outstanding conditions
```

Management verifies physical termination of every original pool before it
accepts a participant's affirmative `shutdown_cleanup_ready?` observation.
An opted-in participant must close admission and verify that earlier obligations
were released or accepted by an identified successor. Its observation must
acquire its own synchronization, perform no I/O, and remain true after closure.
An exception is recorded under its registration key in `read_errors`. A later
observation may try that read again. Missing independent evidence appears as
`:unsupported`. The ordinary drain predicate can allow retained recovery.

Management runs deferred finalizers together under the original shutdown order
only after every required condition is satisfied. A failed finalizer is
reported in `participant_error` and retained for further management. Lost
timer delivery, discarded transport or domain custody, an inconclusive dispatcher
shutdown, and receivers without a positive stopped-custody observation block
finalization. Agent and Workflow registries check their remaining local authority
after their shutdown hooks finish. Retained Agents permit read-only inspection
after a timeout. Just before an eligible finalization, Agent ownership checks
its outstanding leases and closes diagnostic admission under the same lock.
A racing read delays detachment until its lease finishes and management retries.
During an ordinary successful drain, passive execution observers may still hold
their completion leases for a durably suspended approval after physical work and
receiver shutdown have settled. Read leases continue to guard access. Deferred
finalization after an incomplete shutdown additionally requires every original
operation lease, including passive observers, to have settled.
Repeated checks preserve the first failure and avoid repeating finalizers.
If the finalizer sequence unwinds through an interrupt or another nonlocal
exit, management retains the unconfirmed release and lets the interrupt or exit
reach its caller. Loss of the management reply after confirmed finalization
can be observed again without running the release hooks a second time.
This operation keeps the original Runtime stopped and the default binding
intact. A separate terminal management operation can transfer a verified
Agent or Workflow disposition to a designated in-process recipient.

### Transfer a stopped terminal disposition

A host retaining the exact terminal recovery capability can give one management
recipient responsibility for the confirmed terminal fact. For example, a report
Workflow may have committed its final snapshot while losing the save reply and
the first readback. After shutdown, the recipient can read the original Workflow
repository, accept the exact revision and snapshot, and let the old registry
retire the corresponding segment. The original execution observation stays
settled with its earlier diagnostic.

```ruby
# A serial host management service keeps this table through a lost reply.
recipients = {}
recipients[recovery.recovery_id] = recovery.new_stopped_recipient
receipt = recipients.fetch(recovery.recovery_id).reconcile
receipt.outcome  # :confirmed_post or, for a definitive Workflow save failure, :confirmed_pre
```

A service that can lose its reply should retain the recipient in its own
per-operation state **before** calling `reconcile`. On the same recipient a
second call retrieves the accepted receipt without using the source or backend.
A separate recipient is refused after acceptance. A read error, busy read,
active original dispatcher, pool or domain attempt, or a changed owner leaves
the source responsible. Each call must run on an external management thread.
The operation performs a read on the original backend and assumes authoritative
reads ordered after prior transactions. It never writes business records.

| Domain | Transferable evidence | Recipient value |
| --- | --- | --- |
| Standalone Agent terminal | Complete captured proof of the committed target, with matching execution and no child reservation or participant | Immutable `ExecutionObservation` and execution revision |
| Native Agent terminal | Complete captured proof of the parent result and current guarded authority for its original child slots | Immutable parent `ExecutionObservation` and execution revision |
| Workflow terminal | Exact intended snapshot at the expected next revision and original session custody | Immutable snapshot and revision |
| Workflow terminal save definitively failed | Exact authoritative pre-revision, including absence for initial creation | Original failure and `confirmed_pre` |
| Agent pre-state with a captured standalone terminal write | Explicit `retry_save` on the same recipient compares the original pre/post evidence and retries only the captured write | A confirmed post-state can transfer |
| Conflicting or unreadable records, and active continuations | Original retains custody | No transfer |

For a stopped standalone Agent, `recipient.retry_save` can commit the exact
captured terminal write if the original Store still matches the saved pre-state.
The host calls this explicitly. Reconciliation remains read-only. The retry
does not issue provider requests, run Tools, recompute the result, or choose
another Store. An uncertain reply is compared against the same pre/post evidence.
The same recipient can read its accepted receipt after a lost reply.

A host obtains a native recipient with `Agent::OutcomeRecovery#new_stopped_recipient`.
The stopped read compares the original parent revision, journal, retained
references and captured content. The native domain also checks the original
child authorities and their terminal dispositions. An unimported slot without
a terminal acknowledgement can instead be authoritatively absent under its
guard. For example, a completed parent and child may outlive a
lost terminal-save reply. The recipient accepts the parent result and releases
its exact local execution ownership while the persisted parent and child
history holds stay in place. A pending wait, rolled-back save, changed child
authority or unavailable evidence keeps its source. Native transfer is
read-only. A transfer clears only its own blocker from shutdown management.
The host can replace the default Runtime after management confirms all original
owners and the other shutdown participants are ready.

Workflow can establish session custody by an acknowledged live retirement. When
shutdown overtakes the initial save, the dispatcher instead records its exact
started session, registered receiver and retained terminal operation before
disposing of its transport waiter. Management consumes only that record after
the source and recipient verify the durable disposition. A different abandoned
session or queued delivery continues to block Runtime cleanup. If the original
retirement acknowledgement was lost after the domain recorded its exact
retirement, teardown can request a fresh acknowledgement for that same object
and deliver it to the original transport waiter on the original dispatcher.
A missing or mismatched domain record keeps the unaccepted retirement.

Existing terminal reconciliation can observe `ownership_state == :transferred`.
Its `application_state` stays `:pending` because the stopped dispatcher did not
apply the fact to its former live object. The independent recipient retains the
durable observation. An Agent confirmed pre-state still calls for an execution
decision, while Workflow already treats a confirmed pre-state as a failed
terminal save. This procedure needs the original process, capability, and
persisted evidence. It cannot recreate lost process state, re-run callbacks,
bind the default Runtime, or transfer approval or dispatch work.

Internal subsystems can register one shutdown participant per Runtime-local key
through `Runtime#__register_shutdown_participant`. This is an internal lifecycle
contract, not a public extension API or an execution registry. Runtime does not
construct participants or interpret their admission rules.

Each participant implements two required operations:

- `begin_draining` closes admission under the participant's admission lock. It
  must be idempotent, short and nonblocking, and must not call back into Runtime.
  Runtime invokes it under its lifecycle lock when shutdown starts or EventLoop
  fails, so no participant can be registered after closure begins.
- Optional `close_stopped_admission(deferred:)` atomically rechecks outstanding leases and seals diagnostic admission immediately before an eligible finalization. It returns true after closure or false when a racing read keeps the gate open. It must be short, idempotent, nonblocking and free of callbacks into Runtime.
- `wait_until_idle(deadline)` returns whether admitted calls have finished before
  the shared absolute monotonic deadline. Runtime closes every participant before
  waiting, and waits without holding its lifecycle lock. A timeout or failed hook
  makes cleanup incomplete; other participants, pools and timers still receive
  their shutdown calls. Incomplete cleanup prevents default Runtime replacement.

Participants may also implement `after_runtime_shutdown`. Runtime calls it
outside its lifecycle lock after every wait succeeds, EventLoop has stopped,
and pools/timers have shut down successfully. The hook must be idempotent,
short, and perform no I/O; its return value is ignored. A hook exception marks
cleanup incomplete, retains the first failure, and does not skip later hooks.
Completed releases are not rolled back; repeated shutdown returns its cached
result without retrying hooks. A prior closure/wait failure, timeout, or worker
shutdown failure skips finalization during the original shutdown.

`Runtime#__shutdown_participant(key:)` only retrieves an existing participant,
including during/after shutdown. Registration still requires a running Runtime,
even for an existing key. Agent/Team `get` uses lookup without registration;
feature gates reject new ownership changes through retained registries after
closure. Already admitted transitions may finish. Agent ownership waits for
accepted synchronous state operations, construction, purge, unload and pending private-child
release before detaching its references. Team ownership waits for active
construction before clearing its directory. Live idle objects do not themselves
prolong shutdown.

`MultiAgent::AdmissionRegistry.for(runtime)` constructs and registers the shared
coordination admission registry. MultiAgent::HandoffRunner and TeamCoordinator retain that
registry, admit each synchronous call directly and release it in `ensure` after
successful admission. The registry closes admission atomically with respect to
`admit!`; a call admitted before closure is included in the wait, and a call after
closure raises `RuntimeShutdownError`, including after EventLoop failure. The
existing `HandoffError` for duplicate admission remains unchanged.

This tracks the current synchronous Handoff/Team call, not the lifetime or
completion of a durable AgentExecution or TeamExecution. Multi-Agent policy stays
in `multi_agent`; Runtime depends only on the shutdown operations. Application
authors do not register these participants themselves.

Workflow durable admission participates in EventLoop idleness: a Workflow whose
FSMSession has ended but whose durable save is still in flight remains owned until
that save completes and owner-aware admission is released.

Suspended Agent execution owner entries are process-local continuation state and
do not by themselves keep Runtime shutdown waiting. Runtime/process loss does not
imply durable Agent continuation reconstruction.

`Phronomy.reset_runtime!` exists primarily for test isolation and performs a real
Runtime shutdown before resetting configuration. When the first shutdown was
incomplete, explicitly reconcile that original Runtime before calling reset.
A successful deferred finalization permits the explicit reset to detach that
same default. Reset checks the recorded finalization without running participant
hooks again. Its return value is the original shutdown report, including its
historical cleanup status. The separate management report records the subsequent
confirmation. A new default is created by its next user.

## Hosting a standalone Agent through approval

A host can release one suspended Agent and continue using its Ruby process for other Agents. Hold one external claim per mutable Agent while loading, executing, detaching and recording delivery. Persist a new request's reserved execution ID before dispatch. A host uses the existing incarnation-level listener to receive the approval request.

The hosted handle matches the requested approval to its saved wait and local
owner. That owner's execution coordinator submits the detach command to
EventLoop, which rechecks ownership before releasing the Agent. The host waits
for the result before handing the execution to another worker.

For example, worker A starts a fresh reservation with `agent.start_hosted(reservation:, input:)`. If the run finishes directly, `handle.wait_result` returns the ordinary execution result. On an approval notification, call `handle.detach!(approval_request_id: request.id)` outside EventLoop. Success returns an immutable `ApprovalWait` with the execution ID, approval request ID and committed revision. The same handle then returns that wait. The released Agent object cannot be reused. Existing `invoke_async` handles keep their terminal-result contract.

An incorrect or stale approval, outstanding physical work, concurrent operation, live scope or durable retention prevents transfer. A busy response leaves the host responsible for the claim. A spent reservation is rejected. After a verified worker exit, a host can query `store.standalone_approval_wait(agent_id:, execution_id:)` without loading the Agent. A missing or ineligible wait returns nil. Store errors and owner mismatches propagate. Only reclaim a delivery if the original worker is known to have stopped and its claim still matches.

Worker B loads the Agent with an `on_event:` listener, checks the restored request against the accepted answer and calls `approve` with the execution and approval request IDs. The host owns input deduplication and result acknowledgement. For a direct subagent, use the parent's hosted handle as described below.

For a standalone wait, `cancel_async(execution_id)` records the request and
returns an observation that may still show `:suspended`. Check the saved
execution for `:cancelled` before acknowledging cancellation as complete.
Runtime shutdown gives an accepted cancellation time to notify the owner
within the drain deadline. If shutdown prevents delivery, the next owner
loads the same execution and completes the recorded cancellation without
asking for approval again. Loading the Agent can return before this write
finishes. A wait that still needs a human answer requires an event listener.

## Hosting an Orchestrator through a child approval

A Tool generated by `Orchestrator.subagent` requires a parent execution with a
reserved Tool invocation. Standalone callers can use a dedicated Agent Tool or
the direct subagent helper. [Migration and working examples](migrations/orchestrator-subagent-dispatch.md)

A hosted Orchestrator can release its local Agent and one direct subagent when
the subagent is waiting for Tool approval. The parent execution has one reserved
child slot and its current Tool batch contains only the dispatch for that slot.
The host holds exclusive access to both Agents throughout the handoff. It
delivers work to the next worker only after release succeeds.

For example, worker A starts a parent with `start_hosted`. Its listener receives
the child's approval request. A host thread outside EventLoop passes the IDs
from that request to the parent handle.

```ruby
wait = handle.detach!(execution_id: request.execution_id, approval_request_id: request.id)
```

The returned `Agent::ApprovalWait` identifies the child execution, its approval
request and its saved revision. Keep the parent Agent and execution IDs with the
accepted request. Both old Agent objects reject later execution operations.
Worker A can keep unrelated Agent instances and process another request.
The parent's original result handle retains its
`ExecutionRehydrationRequiredError` outcome at this boundary.

Worker B loads the same parent class with its Agent Store, coordination Store
and listener. `parent.resume_async(parent_execution_id)` restores the pending
child and emits the same approval request. Compare its execution and request
IDs with the accepted request. The parent attempt reports
`ExecutionRehydrationRequiredError` while the child is waiting. Obtain the
restored child from its registered class by child Agent ID, call
`child.approve(child_execution_id, approval_request_id:, approved:)`, then
`parent.resume(parent_execution_id)` to import the result. A rejection is a
child outcome. The parent continues according to its own dispatch and Agent
logic.

If the child may need another handoff, the host answers the current approval
through the restored parent on a host thread outside EventLoop. This returns a
hosted handle for the child's operation. If the child finishes, the handle
yields the child result and the parent can import it. If the child requests
another approval, the host can use the handle to release the same pair.

For example, B approves the child's `apply_request` and the same child execution
then asks to call `publish_request`. B uses the first approval's ID to answer and
the second approval's ID to detach. The queue below receives the child approval
events from the listener installed when B loaded the parent. This fixture
requests a second approval within its test timeout.

```ruby
require "timeout"

answer = parent.approve_hosted_child(parent_execution_id,
  execution_id: first.execution_id, approval_request_id: first.id, approved: true)
second = Timeout.timeout(12) { approval_events.pop }
wait = answer.detach!(execution_id: second.execution_id, approval_request_id: second.id)
```

After release, `answer.wait_result` returns the same child `ApprovalWait`.
B sends the existing parent and child execution IDs and the **new** approval
request ID to C. C restores the pair as B did and answers the new request.
The completed first Tool stays recorded in the child execution. While the hosted
answer is pending, read the saved execution to report progress. Calling
`parent.resume` again can advance the parent revision and invalidate the
handoff. Resume the parent after the child finishes. A host handling
arbitrary conversations must observe both approval events and handle completion
(`on_complete`), since the child can finish without requesting another Tool.

A later user request can also start a new hosted execution on the same parent
Agent. Its own child wait can be detached while the earlier terminal
execution's native slot history is still retained.

A wrong approval, another reserved child, overlapping local work, or a pending
cancellation prevents transfer. On `AgentBusyError` the host keeps ownership.
The child remains a coordinated execution in storage, including its original
slot and retention. Once both executions complete in B, these retentions
continue to guard ordinary `unload!`. This handoff preserves slot history.
An application that has finished using that history can separately call
`stores.multi_agent.forget_subagents(agent_id:, execution_id:)` to remove
that execution's subagent extension and release its holds.
The host serializes workers and owns request deduplication, claims, crash
recovery and acknowledgement.

## Releasing a completed Orchestrator and child

A host can release the local owners once the parent has accounted for its direct
child's outcome and both executions have finished. Ordinary result import or a
separate acknowledgement recorded by the terminal parent establishes that
custody disposition. Phronomy keeps the durable reservation, execution results
and both Agents' transcripts. A later worker can load the parent by its Agent
ID and use that conversation for another turn.

For example, after answering the last approval, the worker first lets the
parent import the child's result. It then passes both execution IDs to the
Orchestrator, on a host thread holding exclusive delivery for the pair. Call
this outside an application persistence transaction so the ownership decision
uses committed records.

```ruby
result = parent.resume(parent_execution_id)
parent.unload_with_completed_child!(parent_execution_id,
  execution_id: child_execution_id)
```

The method returns true on release. The parent and any matching resident child
leave the local runtime registry together. Retrying on the released parent
object returns false. A parent reloaded on its own can use the saved pair's IDs
to unload without materializing the child. To display saved results without
loading either Agent, use the Agent Store.

A child may be complete while the parent is still waiting to import its result.
In that case release is premature. Keep the host claim, finish the parent and
then release. Active operations, a scoped owner or a conflicting retention can
also prevent release. The method covers one directly registered child with an
imported result or a matching terminal-parent acknowledgement. It does not sweep
other child instances that the application previously left resident.

Under the existing `on_error: :raise` policy, a failed or cancelled required
child can fail its parent before ordinary import. The final parent transaction
can instead read and acknowledge that exact saved terminal outcome. This does
not mark the child imported, rewrite either failure or release durable holds.
The same unload call can then release the pair once both local owners are free;
a pending child recovery operation still blocks release. See the
[parent acknowledgement contract](architecture/parent-child-terminal-acknowledgement.md).

This acknowledgement is created during new parent terminal commits. Historical
terminal parents with an unimported child and no acknowledgement are not
backfilled by `resume` or unload.

Generic `unload!` and durable deletion continue to honor retention. Use
`forget_subagents` only when the application intends to remove the stored
coordination history. A host that requires business import calls
`forget_subagents(agent_id:, execution_id:, require_import: true)`. Every
child must have a matching terminal reservation and an imported slot. A
terminal acknowledgement alone keeps the history and raises `AgentBusyError`.
The default is the existing explicit history removal policy, which the host
can select once it no longer needs the coordination records. Both policies
retain the extension and its holds while an identified local Agent has unfinished
physical work. Retry after that work settles. Coordinated pair unload can precede
history removal. During removal the current Runtime reserves absent owners
against fresh materialization and rechecks the stored evidence under the guards.
The host can then drop its references to the unloaded Agent and its handles.

## Delivering an event to a saved Workflow wait

A worker can restore a particular visit to a declared Workflow wait. The host holds
one claim for the Workflow instance, selects the matching Workflow definition,
and identifies the saved revision that should receive the event.

For example, a parent waiting for a review stores the child's Agent and execution
IDs in its context. A worker verifies the completed child result against those IDs.
While it owns the parent claim, it calls the following method with the revision
recorded for that wait:

```ruby
workflow.send_saved_event(workflow_instance_id: parent_id,
  expected_revision: wait_revision, event: :review_ready, input: {answer: answer})
```

A later visit can have the same phase and fields but a different revision. The
earlier delivery raises `Persistence::StateConflictError` before its transition
executes. A transition whose guard rejects the input raises `ArgumentError` and
leaves the checkpoint available for a corrected event. After an
acknowledgement is lost, the host checks the durable parent state for evidence
of this child's result before acknowledging or retrying the message. It must
retain the original wait revision throughout retries.

The host keeps its claim from reading the parent through committing the transition.
Two workers could otherwise both run application actions before storage detects a
conflict. The application must also restore the same Workflow definition and
configuration. A revision identifies a stored state for one durable instance;
do not delete and reuse its ID while old deliveries might still arrive. The
revision does not identify deployed code or make an external Tool effect repeatable.
A pending in-process `task_state` cannot be restored with this operation.

## Further design records

The `docs/decisions/` directory contains the historical and current Architecture
Decision Records. When an older ADR is superseded, use the superseding
section/current ADR as the active design contract and keep earlier documents as
historical rationale.
