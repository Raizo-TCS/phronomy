# Result composition and Execution

Choose the entry point by what the block returns and whether the caller waits.
To upgrade from v0.39.0, see the [v0.40.0 migration guide](migrations/invocation.md).

| Block contract | Wait on the calling thread | Receive an `AsyncResult` |
| --- | --- | --- |
| Synchronous work returning a plain value | `Invocation.run` | `Invocation.run_async` |
| Short starter returning an `AsyncResult` | `Invocation.compose` | `Invocation.compose_async` |

With no positional argument, a block describes one job. A single job yields its
value or raises its original error when awaited. With an array, supply a common
block or pass an array of independent procs. An explicit block treats even procs
as data. A batch always produces ordered `Execution::Outcome` records.
Only a batch accepts `max_concurrency:`, a positive integer or nil.

```ruby
contents = Phronomy::Invocation.run { File.read(path) }
reads = Phronomy::Invocation.run_async(paths, max_concurrency: 2) { |p| File.read(p) }
reads.wait_result.each do |outcome|
  raise outcome.error unless outcome.status == :completed
  contents = outcome.value
  puts contents.bytesize
end
mixed = Phronomy::Invocation.run([-> { File.read(path) }, -> { File.size(path) }])
```

Synchronous blocks execute on workers. Returning an async handle there is a
type error. A composition starter receives the invocation as its last argument,
after the item if there is one. It must return promptly on the EventLoop.
The asynchronous entry point can return before or after the first starter runs.
Use completion or a separate start signal to coordinate with it.

## Invocation, individual results and fan-in

```ruby
require "phronomy"

def collect_answers_async(agents, question:, invocation_context: nil)
  Phronomy::Invocation.compose_async(
    agents, timeout: 30, invocation_context: invocation_context
  ) do |agent, invocation|
    agent.invoke_async(question, invocation_context: invocation.context)
      .map { |response| response.fetch(:output).strip }
  end
end

# Each outcome identifies the original input position, including failed JOBs.
outcomes = collect_answers_async(agents, question: "Explain the tradeoff").wait_result
outcomes.each do |outcome|
  puts [outcome.index, outcome.status, outcome.value, outcome.error&.message].inspect
end
```

`agents` contains separately generated or loaded Agent instances. Use each
Agent's materialization listener for lifecycle/progress events. Result handling
uses the AsyncResult returned by the invocation.

Batch positions are shallowly copied before any job starts. Starters run in
input order up to the concurrency limit. Worker scheduling and completion order
can differ. Move blocking work in a starter to `Invocation.run_async` and return
its handle. No worker is reserved to wait for a starter's result.

Zero, one and many inputs all produce an Array of Outcome records. Empty input
still validates parameters and rejects an already-expired deadline or cancelled
token before completing. `Invocation.compose` starts the same execution once and
waits for its Outcome Array. The synchronous entrance is rejected on EventLoop
even for empty or already-completed inputs.

## map and flat_map

| Operation | Success callback | Derived result |
| --- | --- | --- |
| `result.map { ... }` | Returns any value | That value, even when the value itself is an AsyncResult |
| `result.flat_map { ... }` | Returns an AsyncResult | Waits for and adopts that inner result's terminal value/state |
| `result.on_complete { \|value, error\| ... }` | Independent completion notification | Returns the original result; the callback does not transform it |

A callback can run immediately during registration or on the completing thread.
There is no callback thread guarantee. `map`/`flat_map` block StandardError
failures become failures of the derived result, preserving the original error.
A wrong `flat_map` return becomes a TypeError failure. Missing blocks raise
ArgumentError at registration. A source or inner **cancelled state** propagates
as cancelled with the original error. A failed CancellationError, or one raised
by an application transformation, stays failed.

For example, extend each JOB through a second Agent before returning its result:

```ruby
evaluations = Phronomy::Invocation.compose_async(pairs, timeout: 30) do |pair, invocation|
  context = invocation.context
  pair.fetch(:author).invoke_async(question, invocation_context: context)
    .flat_map do |answer|
      pair.fetch(:reviewer).invoke_async(answer.fetch(:output), invocation_context: context)
        .map { |review| review.fetch(:output) }
    end
end
```

If a batch starter raises StandardError or returns something other than an
AsyncResult, its position records a failure. Other starters can continue. Once all final results settle,
the whole execution succeeds with the Outcome Array even if it contains
individual failures or cancellations.

## Outcome records and whole-execution deadlines

`Execution::Outcome` has read-only `index`, `status`, `value` and `error` fields.
The returned Array and its records are frozen. Values and original exceptions
are retained by reference, without deep copying or freezing application objects.

| Whole execution | Whole AsyncResult | Available records |
| --- | --- | --- |
| Delivery stopped before a terminal decision | failed, ExecutionIncompleteError | `error.outcomes` and any original `error.cause` |
| All JOBs settled | completed | Successful value is the Outcome Array |
| `timeout:` won | failed, ExecutionTimeoutError | `error.outcomes` |
| Explicit or inherited token/deadline cancellation won | cancelled, ExecutionCancellationError | `error.outcomes` |

Record statuses are `:completed`, `:failed`, `:cancelled`, and, in an interrupted
snapshot, `:unfinished`. Unstarted JOBs also have unfinished records. This is
not another terminal state of AsyncResult. A JOB's record refers to its final
returned result, so completed transformed values are retained; an unfinished
inner `flat_map` result makes that JOB unfinished.

Invocation decides the batch outcome when its parent state machine handles
the final completion or a cancellation event. Engine delivers these events
in order. The timer callback posts a cancellation event with a timeout reason.
Completion handling makes no clock comparison. A decision survives subsequent delivery failure.
A known registration refusal preserves the original error. An uncertain
registration fails as incomplete, without automatic resubmission. At timeout
or cancellation the parent fixes the records before requesting child
cancellation. Later notifications cannot rewrite those records. It does not
retroactively decide using physical worker completion timestamps.

`timeout:` covers fan-out start through the final JOB results reaching fan-in.
`nil` adds no deadline. Zero or negative values fail before starting JOBs. It
accepts finite real Numeric values usable as elapsed seconds; other types raise
TypeError, and non-finite/complex values raise ArgumentError. These checks occur
before JOB starts or cancellation subscriptions.

`cancellation_token:` accepts nil or a CancellationToken (including subclasses).
`invocation_context:` accepts nil or an existing InvocationContext (including
subclasses). Other types raise TypeError at the Invocation boundary.

`AsyncResult#wait_result(timeout:)` sets only that caller's wait limit. It does not
cancel or alter the underlying result. Pending waits are forbidden on EventLoop.
An individual worker timeout keeps its TimeoutError failure; an individual
deadline token keeps the cancellation state. These are distinct from the whole
execution's errors and snapshot.

## Context, cancellation and ownership

Pass `invocation.context` explicitly to an Agent or to
`Invocation.run_async(invocation_context: ..., cancellation_token: ...)` for work
belonging to that execution. The result is bound before it returns to the app;
its `map`/`flat_map` continuations inherit the scope. A continuation checks the
scope before running. Explicitly passing the context again when starting an
inner operation also covers cancellation after the continuation has begun.

An optional existing context contributes its user, policy, budget and tracing
information by reference. Invocation derives a new context without modifying
the supplied one. Existing context cancellation/deadline and the explicit
Execution token/timeout all remain effective. Controls connect one way into a
private token. Cancelling one execution or an individual operation does not
cancel a parent's or another caller's shared token. Agent and worker admission
combine the individual token with the context's controls.

Scope cancellation stops unstarted scoped operations/transformations and requests
cooperative cancellation of running operations. It does not use Thread#raise,
roll back effects, or guarantee physical worker termination. Offload work and
owned composition steps retain their physical-completion tracking after logical
cancellation. `on_complete` notifications still run, and suppressed framework
continuations settle as cancelled rather than remaining pending.

The parent waits only for registered JOBs' returned final results. If a JOB
starts X and Y but returns Y, the app is responsible for X. Normal completion
does not discover, join, or sweep-cancel X. If the app explicitly supplied this
scope to X, its API's cancellation and closed-scope start restrictions still
apply. A normally closed context cannot be reused to start another operation.

## Observing work started elsewhere

```ruby
# Source started under its original owner and controls.
shared_result = existing_agent.invoke_async(question)

run = Phronomy::Invocation.compose_async([shared_result], timeout: 5) do |source, invocation|
  invocation.observe(source).map { |response| response.fetch(:output).upcase }
end
```

`observe` returns a distinct scoped result. It does not restart, rebind or cancel
the source, its existing continuations, or its physical work. A JOB may also
return an external result directly if it only needs to wait for it.

`AsyncResult.all_settled(results)` is the public wait-only API. It accepts an Array
of AsyncResult instances/subclasses, snapshots the positions, and preserves order
and duplicate positions. Invalid elements cause an immediate TypeError before
any source is subscribed. It accepts an empty list and has no timeout/cancel
parameters. It does not own or infer scopes from its sources. If subsequent
transformations should be scoped, explicitly use
`invocation.observe(AsyncResult.all_settled(results)).map { ... }`.

## Whole-result processing and existing layers

The whole AsyncResult is the scope exit. An outer `map`/`flat_map` does not inherit
or extend the completed inner scope, whether registered before or after fan-in.
For example, vote counting belongs in an outer `map`. A slow save belongs in an
outer `flat_map` returning `Invocation.run_async(timeout: 5) { ... }`. That new
operation's five seconds start when it is invoked, independently of the first
execution's deadline. There is no `compose` argument or separate fan-out entrance.

Invocation implements the runner contract defined by Execution. Engine drives
the supplied state machine. Orchestrator remains above the Agent layer.
Its `dispatch_parallel[_async]` retains Agent construction, knowledge
inheritance, bounded active children and `on_error` policy, and delegates its
runtime coordination to Invocation. AgentExecution remains the durable Agent
record; ExecutionCoordinator keeps admission, persistence, approval, recovery
and terminal barriers while reusing the common context/control binding.

## Direct Orchestrator children

Direct dispatch owns children while preparing and invoking them, then transfers
successful children through returned result identifiers. Children whose results
are discarded need a safe release path or an explicit retained-owner error.
Runtime's strong ownership remains necessary for successful Agent reuse.

For example, a successful `subagent` result includes `agent_id`, so the caller
can retrieve that same child and use or unload it. A failed child in
`dispatch_parallel(..., on_error: :skip)` is released before its ordinary failure
becomes `nil`. If `on_error: :raise` discards the entire result array, successful
siblings are also released because their identifiers are not being returned.

Children are materialized when their JOB starts, with construction and inherited
knowledge writes off EventLoop. Queued JOBs that never start do not create Agent
owners. Invocation cleanup follows physical completion; a logical cancellation
does not authorize unloading a still-running child. Stored Agent history is
preserved by unload, and direct calls do not create durable parent executions.
The parent's knowledge snapshot is still read synchronously at dispatch entry;
this does not add default knowledge-inheriting dispatch support on EventLoop.
An EventLoop caller must use `inherit_knowledge: false` under the existing rule.

A timeout or explicit whole-execution cancellation also does not return a normal
result array. Completed child payloads in the execution error remain useful
history, but do not promise live child owners after release.

Direct helpers retain their child return-or-release obligation until it settles.
For example, an unanswered child approval at the finite shutdown deadline leaves
cleanup incomplete and retains the Runtime. It is not the ordinary standalone
Agent saved-wait shutdown path, and it does not imply hosted parent/child detach
support. No answer or forced release is invented to make shutdown complete.

Safe-release failures discovered before observed completion raise
`Orchestrator::ChildCleanupError`, even with
`on_error: :skip`. Its `failures` array contains `{agent:, error:}` records for
exact retained owners; `primary_error` and `result` preserve the available
operation failure and result. A result payload is not a promise that its Agent
remains loaded; the `failures` records identify the owners still requiring care.
Resolve approval or recovery requirements before
retrying the failed owner's `unload_async`. Retrying release does not repeat the
child's business operation. The caller must not treat this error as an ordinary
discarded child failure.

If timeout or cancellation has already settled the outer result while a child
is still running, later cleanup cannot replace that earlier result. A late
release failure retains the owner and reports its `agent_id` and cause through
the configured logger, or a warning when no logger is configured. Applications
needing direct access to every child throughout cancellation should create and
own Agents explicitly, then compose their results with Invocation.

Cancelling an observation handle alone is not a durable transfer of ownership.
Retain and observe the operation, or use its explicit cancellation policy and
inspect completion. No new background cleanup service, generic Registry or
automatic approval is introduced. The hosted durable subagent path keeps its
separate saved parent/child and approval contracts.

## Development-release migration

- Replace `Phronomy::Task` with `Phronomy::AsyncResult`. The old constant and file
  are removed; there is no compatibility alias.
- Replace `orchestrator.fan_out(agent: klass, inputs: inputs, ...)` with
  `orchestrator.dispatch_parallel(*inputs.map { |input| {agent: klass, input: input} }, ...)`
  when keeping Orchestrator's Agent construction/knowledge/concurrency policy.
  Use Invocation directly for application-defined JOB result composition.
- Replace the asynchronous equivalent with `dispatch_parallel_async` or
  `Invocation.compose_async` as appropriate. `fan_out` and `fan_out_async` are removed.
- Keep per-incarnation listeners at Agent creation/load. This change introduces
  no invocation listener blocks, Proc persistence, durable result transforms,
  callback acknowledgements or new scheduler.

See examples `32_async_composition` for complete basic and asynchronously
evaluated majority-vote applications, and `23_bounded_parallel` for bounded
Agent dispatch. Examples must depend on a core commit containing these APIs.
