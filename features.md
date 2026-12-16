# Features and API stability

API means Application Programming Interface in this document.

Phronomy is pre-1.0. Minor releases may include breaking changes even to APIs
labelled Stable; patch releases should remain non-breaking. Consult
[`CHANGELOG.md`](../CHANGELOG.md) when upgrading.

- **Stable** — API is considered complete and suitable for production use.
- **Beta** — functionality is complete and tested, but signatures or behaviour may evolve in a minor release.
- **Experimental** — functionality may change without notice and is not recommended as a long-term compatibility boundary.

The `main` branch contains unreleased development work. Pin a released gem version
for production deployments.

## Core building blocks

| Feature | Stability |
|---|---|
| **Workflow** — Stateful, branching workflows with `wait_state` and explicit events | Stable |
| **Agent** — Stateful ReAct-style agents with stable `agent_id`, one mutable live owner per Runtime, persistence-backed execution state, canonical history, and conversation context | Stable |
| **Tool authoring façade** — `Phronomy::Tool::Base` is the public authoring name for the existing Capability base class; the legacy namespace remains compatible | Beta |
| **Unified Persistence** — One transaction domain for Agent, Team, and Workflow state; a domain-facing `Persistence` composes a record-oriented `Storage::Backend`; live Agent/Workflow state remains owned by Runtime/session authority between durable commits; custom backends implement the documented Backend SPI, including Storage-owned active-execution constraint notifications translated by domain repositories, and repository/transaction semantics | Beta |
| **LLMAdapter SPI** — `Phronomy::LLMAdapter::Base#complete` / `#stream` define the Beta call-adapter extension boundary; Phronomy owns async/offload wrapping | Beta |
| **Before-Large-Language-Model (LLM) Input Hook** — Three-tier per-call LLM input customization via `before_llm_input` and `LLMInputPatch` | Stable |
| **Context Management** — Journal + Context Policy + per-LLM-call Manifest with token-budget-aware selection and protocol-safe Tool Call / Tool message dependencies | Stable |
| **Filters** — Input/output transformation and blocking via `Filter::Base` | Beta |
| **`PromptInjectionFilter`** — Built-in pattern-based prompt-injection filter | Beta |
| **Capability redaction/result-size controls** — `redact_params` and `max_result_size` | Beta |
| **Output Parser** — JSON and Struct-mapped parsers for structured LLM responses | Stable |
| **Tracing** — Pluggable logical-operation span observability with bounded automatic coverage | Stable |
| **Error Taxonomy** — Provider errors translated to Phronomy transport/authentication/rate-limit/context errors | Beta |
| **Optional failure reason codes** — `Phronomy::Error#code` and `code:` retain domain-supplied reasons in saved Agent/Team diagnostics; [meaning and compatibility](failure-reason-codes.md) | Beta |

The RubyLLM backends also translate identified Faraday timeout and connection
failures to the owning `LLMAdapter::TransportError` or
`Embeddings::TransportError`, retaining the original cause chain. A stream may
have delivered partial output before failure; this classification does not imply
that retry is safe. Callback failures and execution cancellation/deadlines keep
their identity. See [transport error boundaries](architecture/transport-error-boundaries.md).

Agent definition lineage is separate from Agent instance identity. A named
concrete Agent may declare `agent_definition version: N`; when `id:` is omitted,
its fully-qualified Ruby class name is the stable `agent_definition_id`.
Applications may keep a lineage independent of Ruby constant naming with an
explicit `id:`. Concrete subclasses declare their own definition revision
rather than implicitly inheriting the parent revision. The Stable
`before_llm_input` context exposes the semantic revision as
`agent_definition_version`.

## Knowledge and integration

| Feature | Stability |
|---|---|
| **Knowledge** — Journal-backed persistent Agent context registered with `knowledge:` / `add_knowledge`, selected per LLM call by Context Policy | Beta |
| **`VectorStore#size`** — Document count for InMemory, RedisSearch, and Pgvector backends | Beta |
| **Storage::AsyncClient** — `transaction_async` runs a raw backend transaction on one worker and returns AsyncResult; [usage and lifetime rules](migrations/storage-async-client.md) | Beta |
| **PersistenceComposition resource catalogs** — Since v0.35.0, `resources` / `agent_resources` expose canonical frozen declarations for full or Agent-only backend construction; [ownership and example](persistence-backends.md#supplying-a-backend-catalog) | Beta |
| **VectorStore::AsyncClient** — `add_async` / `search_async` / `remove_async` / `clear_async` offload the synchronous Backend SPI through Phronomy and return `AsyncResult`; native async override is not part of the current Backend SPI | Beta |
| **Embeddings::AsyncClient** — `embed_async` offloads synchronous `embed` through Phronomy and returns `AsyncResult` | Beta |
| **Model Context Protocol (MCP) Tool** — `Phronomy::Tools::Mcp` integration through the official `mcp` gem | Beta |
| **Agent Tool** — `Phronomy::Tools::Agent.from_agent` exposes a child Agent as a Tool without occupying a worker while waiting | Beta |
| **Ordered event delivery** — Explicitly require `Phronomy::Integrations::OrderedEventDelivery` for bounded ordered delivery outside lifecycle callbacks; [lifetime and failure rules](ordered-event-delivery.md) | Beta |
| **Vector Search Tool** — `Phronomy::Tools::VectorSearch` wraps VectorStore and Embeddings adapters | Beta |

Applications previously calling async methods on backend objects must
[move those calls to explicit clients](migrations/vector-async-clients.md).
Backend authors continue to implement the synchronous SPI only.

## Execution and reliability

| Feature | Stability |
|---|---|
| **EventLoop** — Runtime-owned event-driven execution core shared by Agent, ToolInvocation, Workflow, and MultiAgent sessions; single writer for Phronomy-managed live Agent execution state | Beta |
| **Agent execution result authority** — Session-local routing plus current FSM state and purpose-specific semantic IDs (`llm_call_id`, `tool_invocation_id`) reject stale async results | Beta |
| **Exact Agent execution results** — `start_reserved_async`, `resume_async` and `resume` return confirmed terminal results, including saved `OutputError` failures, separately from operation failures; [contract and migration](architecture/structured-output-and-scope.md#exact-execution-results) | Beta (behavior changed in v0.37.0) |
| **Agent scope and unload** — `Agent.open_scope` owns newly acquired Agents; `unload_async` / `unload!` release idle incarnations without changing saved state, with typed invalidation and cleanup failures; [contract](architecture/dx05-agent-scope.md) | Beta |
| **Agent live ownership/admission** — Runtime owns one mutable live Agent per `agent_id`; EventLoop rejects competing same-Agent top-level executions while suspension retains the logical execution slot; Persistence admission remains durable defense | Beta |
| **Workflow durable admission** — Same-process admission is keyed by durable `workflow_instance_id` from pre-hydration admission through the durable terminal/halted save barrier; admission-owner representation is Runtime-internal | Beta |
| **`invoke` / `invoke_async`** — Blocking and non-blocking Agent/Workflow entry points | Stable |
| **Agent async events** — one Runtime-only `on_event` listener is bound at Agent `new` / `create` / `load`; invoke/stream operations publish through that listener and streaming additionally emits `:token` | Beta |
| **`stream` / `stream_async`** — Event callbacks execute on EventLoop and must return quickly | Beta |
| **`stream_callback_error_policy`** — Terminal event callback error policy (`:report` / `:fail_task`) | Beta |
| **AsyncResult completion contract** — `AsyncResult` is the common caller-facing completion handle for EventLoop/FSMSession lifecycles and OffloadPool work | Beta |
| **`AsyncResult#map`** — Application-level AsyncResult result transformation and error propagation | Stable |
| **`AsyncResult#flat_map` / `.all_settled`** — Asynchronous chaining and input-order observation of terminal results | Beta |
| **`Invocation.compose` / `.compose_async`** — Start asynchronous operations on the EventLoop and collect their final results | Since v0.40.0 |
| **Settled AsyncResult factories** — Public `AsyncResult.completed` / `AsyncResult.failed` represent already available application results without starting execution | Beta |
| **`Invocation.run` / `.run_async`** — Submit synchronous operations to workers and wait or receive an AsyncResult | Since v0.40.0 |
| **CancellationToken** — Cooperative cancellation with explicit `cancel!`, lazy monotonic deadlines, and callback registration | Experimental |
| **Tool `execution_mode`** — `:cooperative` for short EventLoop-safe work; `:offloaded` for synchronous work that must stay off EventLoop | Experimental |
| **OffloadPool sizing** — `offload_pool_size` / `offload_queue_size`; named pools available for application-owned isolation | Beta |
| **InvocationContext** — Explicit cancellation/deadline/policy plus observability-correlation context for Agent and Workflow invocations | Beta |
| **Metrics** — OffloadPool active/queue/abandoned metrics plus EventLoop queue/lag metrics | Beta |
| **Runtime lifecycle** — Runtime-owned EventLoop and terminal `Runtime#shutdown`; use the result's `cleanup_complete?` for resource release and `clean?` for a graceful shutdown; [cleanup migration](migrations/cleanup-audit.md) | Beta |

## Agent and workflow patterns

Agent Tool batches use a single ordinary RubyLLM chat path. Agent owns Tool
authorization, dispatch and the barrier before the next Provider request;
concurrency remains governed by Tool execution modes and Runtime capacity.
The obsolete `parallel_tool_execution` configuration accessor has been removed.
See the [migration guide](migrations/parallel-tool-chat-removal.md).

| Feature | Stability |
|---|---|
| **Workflow asynchronous pattern** — `task_state` starts an `AsyncResult`, applies its successful value once to the current state entry, and then evaluates ordinary transitions; `Workflow#signal` remains the application event API | Beta |
| **Durable Handoff** — `MultiAgent::Handoff` and `MultiAgent::HandoffRunner` persist responsibility, immutable Context and exact Target reservation in one Persistence domain; current graph wiring is required for continuation | Beta |
| **GeneratorVerifier** — Generator-Verifier loop with application prompts, Agent-validated output schemas and explicit output failures | Beta |
| **`Phronomy::MultiAgent::Orchestrator`** — Parallel subagent dispatch, fan-out, and `subagent` DSL | Beta |
| **Hosted child approvals** — An Orchestrator can release a single direct child and its parent at successive Tool approvals within the same child execution. The host transfers exclusive ownership between workers. [Contract](runtime-and-concurrency.md#hosting-an-orchestrator-through-a-child-approval) | Beta |
| **Completed native child release** — A host can unload the local Orchestrator and its finished direct child while preserving their saved results, conversation and coordination history. [Contract](runtime-and-concurrency.md#releasing-a-completed-orchestrator-and-child) | Beta |
| **`Phronomy::MultiAgent::TeamCoordinator`** — LLM coordinator with stateful worker Agents | Beta |
| **`Phronomy::MultiAgent::SharedState`** — Sequential peer-agent coordination through an invocation-local findings store; default member derivation preserves Phronomy authoring settings through `Agent::Base.with_tools`; see the [sharing contract](shared-state-sharing.md#deriving-an-agent-with-a-complete-tool-set) and [namespace migration](migrations/shared-state-multi-agent.md) | Experimental |
| **Agent Tool composition** — `Agent::Base.with_tools(definitions, id:, version:)` derives a class with a complete replacement Tool map while preserving Phronomy authoring settings and filters; [contract](shared-state-sharing.md#deriving-an-agent-with-a-complete-tool-set) | Experimental (since v0.33.0) |
| **Custom shared data and Tools** — `SharedState.sharing(provider, id:, version:)` and `SharedState::Binding` connect application-owned stores and Tool definitions without private overrides; [contract and executable example](shared-state-sharing.md) | Experimental (since v0.33.0) |
| **Human-in-the-loop approval** — durable suspension publishes `:approval_required` through the Agent listener; `approve` / `approve_async` resumes the same logical `execution_id` with a fresh FSMSession incarnation | Beta |
| **`tool_approval_policy`** — Application-defined allow/approve/reject policy using a value-only `ApprovalEvaluationRequest` without live Agent/Tool references | Beta |

For Handoff, Application `HandoffPolicy` controls what may cross the Source/Target
boundary. Transferred Handoff Context is immutable request-scoped material rather
than automatic Target Journal/Knowledge adoption. Target Context Policy still
selects what enters each individual Target LLM call.

## Public API boundary

The feature tables above describe the primary APIs intended for gem consumers.
Source declarations marked `@api private`, including most EventLoop/FSMSession and
OffloadPool internals, are implementation details and may change without the same
compatibility guarantees.

The YARD `@api` classification is independent from Ruby language visibility in
both directions. `@api public` marks a compatibility contract, but the Ruby
visibility still follows the intended calling model. `@api private` means
"internal/no compatibility promise" and does not require a Ruby `private`
declaration; some internal methods remain Ruby-public because Phronomy components
call them through explicit receivers.

`AsyncResult` is the caller-facing completion abstraction. Framework components own
settlement (`complete` / `fail` / `cancel!`); application code observes Tasks via
`wait_result`, `on_complete`, `map`, and state readers. Operation-wide cancellation
is requested through the `CancellationToken` accepted by the API that created the
AsyncResult.

Persistence Backend SPI methods, LLMAdapter methods, and other documented
extension contracts are deliberate exceptions to the ordinary
application-facing interpretation of `@api public`: they are compatibility
contracts for implementers. Extension implementations must not depend on Runtime
private execution objects such as EventLoop/FSMSession/OffloadPool operation
records or EventLoop Agent execution entries.

`Phronomy::StateStore` is no longer a public backend abstraction. Workflow
durability is provided through `Phronomy::Persistence#workflow_states`; see the
0.19 migration guide when upgrading code that used `state_store:`.

For current architecture/authority boundaries, start at
[Architecture](architecture.md). Archived historical design material is not a
current compatibility contract.

## Advanced and internal APIs

| Feature | Stability |
|---|---|
| **`Phronomy::Diagnostics`** — Snapshot of EventLoop lag/queue state and OffloadPool activity | Experimental |
| **`Phronomy::Testing::FakeClock`** — Test-only deterministic clock helper | Beta |
| **`Phronomy::Testing::PersistenceContract`** — Explicitly loaded RSpec conformance suite for custom Persistence backends | Beta |

`Phronomy::Testing::PersistenceContract` is available only after explicit
`require "phronomy/testing/persistence_contract"`. Ordinary
`require "phronomy"` and production eager-load do not load RSpec.

For runtime ownership and the distinction between public lifecycle APIs and
private execution machinery, see [Runtime and concurrency](runtime-and-concurrency.md).

### Durable semantic coordination (V2 revision 2)

Static `Orchestrator.subagent` Tools invoked inside a parent AgentExecution reserve
child Agent/execution identities before dispatch and reuse retained outcomes.
Direct `dispatch_parallel` calls retain Agent-specific policy and use the common
runtime Execution engine. The redundant `fan_out` / `fan_out_async` APIs are removed.
`Orchestrator#resume(execution_id)` continues retained parent coordination.

`TeamCoordinator` requires `team_definition id:, version:` and provides
`create`, `load`, `get`, `resume`, `executions`, `result` and scoped `cancel`.
Team tasks, worker assignments, exact child identities and aggregate outcomes
are durable facts. Workers still execute sequentially through the existing Agent
engine. `schedule` and `aggregate` must be pure and replay-safe; aggregate returns
canonical JSON data. Default assignment results have string keys and error data
contains class/message strings. Arbitrary Ruby objects are not durable results.

`Persistence#execution_result` / `team_execution_result` read exact results;
`list_executions` / `list_team_executions` discover retained active and terminal
runs by known owner ID. Reads do not load Runtime owners or deliver callbacks.
The cursor is an exclusive lexical execution ID and limit must be positive.
Retention and request correlation remain Application/backend policy.

Guarantee: confirmed outcomes are reused, unfinished work keeps its semantic ID,
and external outcome uncertainty uses Agent Recovery. For F1/F4 this is
conditional on a conforming retained Persistence domain and compatible current
wiring. InMemory provides transaction/CAS semantics but is not durable disk storage.
Callbacks/streams/Tasks are Runtime observations; there is no restart-spanning
notification outbox, ACK, synthetic fan-out execution or external exactly-once
claim. See [the migration](migrations/durable-semantic-coordination-v2.md).

`Persistence#handoff_result(source_execution_id)` also resolves the exact Handoff
turn read-only, including a current absent-but-reserved Target, without graph or
Agent hydration. Purging an idle main Agent removes its Handoff anchor; pending
coordination rejects purge rather than discarding its reservation.

Structured output and symmetric lifetime details: [contract and migration](architecture/structured-output-and-scope.md).
