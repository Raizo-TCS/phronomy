# r8 unit 8: C04 Tool child progress and C06 operation boundaries

Contract placement follows ownership of domain meaning, invariants and operations.
C04 owns the lifecycle of a Tool invocation inside an Agent. Calling a Tool does
not transfer that lifecycle to C06. This unit completes the scoped Tool child FSM
separation left by unit 7; it does not certify all of C04 or the overall target.

| Owner | Responsibility |
| --- | --- |
| Agent ToolInvocationTransitions | Child phases, ordered automatic/external transitions, legal event sources and recursion bound |
| Agent ToolInvocationActions / ToolInvocation | Validation/authorization orchestration, approval waiting, dispatch eligibility, outcome application and parent notification |
| Agent ExecutionEnvironment | The original Agent connection for authorization and default Tool submissions, operation supervision and session creation |
| Agent ToolSessionBuilder / PhaseMachineBuilder in runtime_binding | Concrete FSMSession/EventSink construction and state_machines adaptation of Agent-owned rules |
| Tool Operation | Public submitter compatibility, execution-mode validation, standard/custom dispatch, completion protocol and result adaptation |
| Tool ToolExecutor | Inline cooperative work or a single callable for the caller to submit |
| Execution / _ExecutionSubmitter | Execution submission and completion semantics; concrete resource selection stays in the supplied connection |

## What changed

ToolInvocationSessionBuilder previously repeated external transitions in both its
event map and state_machines DSL while also constructing sessions and executing
Agent entry operations. The new child policy owns one immutable transition set.
The concrete phase machine and FSMSession source admission read that set. The
existing parent FSM adapter accepts a policy, so no second domain-aware FSM
implementation is introduced. Entry operations remain executable Agent code.

ToolInvocation now requires its owning execution environment for authorization
and execution. It no longer selects Runtime.instance, inspects EventLoop, creates
an ExecutionRegistry connection or selects ToolExecutor. The parent Agent and
recovery already retain the environment from unit 7; the same environment now
supplies Tool child entry operations. Authorization captures immutable command
data before submission. Worker completion delivers an outcome, and serial event
delivery applies live state.

The public `Tool::Operation.call_async` and Agent both use the internal
`Tool::Operation::Dispatch.call`. It selects the standard or custom protocol
and validates the execution mode and completion handle. Cooperative work runs
inline. A custom `call_async` receives the original arguments, cancellation
token and configuration. It retains control of execution and returns its own
handle. Neither path invokes the supplied submission block.

For standard offloaded work, `ToolExecutor` yields a zero-argument callable
once. The caller's block returns the original completion handle.

| Caller | Submission policy |
| --- | --- |
| Agent ToolInvocation | Submit to the retained environment with `admission: :immediate` and the same cancellation token. Engine maps this to `on_full: :raise` at the pool. |
| Public Tool operation | Forward `on_full:` unchanged to an external submitter. For the default Execution destination, translate it to the corresponding admission policy. |
| Direct Tool::Base call, including a custom override that calls `super` | Use immediate admission on the default Execution destination and preserve the synchronous delegate. |

Immediate admission never waits for a free queue slot. Accepted work may
still queue behind another operation. Rejection propagates once, without
resubmission. See [ADR-068](../decisions/068-agent-tool-child-progress-and-tool-operation.md).

The executor builds the worker callable in a separate method that receives
only the synchronous delegate, arguments and cancellation token. Creating
the callable in the method that receives the submission block can keep that
block and its owner reachable while the callable is queued. The worker still
retains the Tool and inputs needed to perform the call.

Tool::Operation.with_result_transform owns the synchronous/custom-async Tool
decoration mechanism formerly embedded in Agent::ToolBinding. Agent still chooses
its configured filters and their meaning. Custom async mapping uses
AsyncOperation.map and preserves physical completion after logical cancellation.
As before, an override that itself calls an already decorated synchronous method
can transform twice; this unit does not rewrite arbitrary application overrides.

## Preserved behavior and limits

Authorization completion keeps cancelled > failed > rejected > approval wait >
authorized priority. Execution completion keeps cancelled > failed > completed.
Validation keeps failure > completed schema handling > authorization. Explicit
approve/reject/dispatch/cancel events keep their legal source phases.
Start execution still precedes mark_running!, preserving dispatch eligibility.

Approval/recovery create fresh FSMSession routing IDs while retaining durable
execution, Tool call and invocation IDs. Parent sinks are session-local. This
change does not alter persistence schema, CAS revisions, approval snapshots,
causal dispatch preparation, stale-result handling, single-writer ownership or
terminal persistence after physical quiescence. Cancellation/timeout do not undo
external effects or forcibly stop workers; exactly-once effects are not promised.

The new tests cover all 48 child guard combinations, legal event sources,
standalone policy loading without Engine/state_machines, worker-result isolation,
owning-environment submission, fresh recovery routing, custom call_async and
physical-completion-aware result transformation. Existing parent transition,
approval, recovery and shutdown suites remain acceptance gates. The AST gate now
also rejects concrete Engine/FSM references and ToolExecutor selection in Agent
tool_execution. Static gates are scoped; they do not prove every dependency valid.

MultiAgent/Workflow FSM and Runtime connections, Workflow durable children,
other concrete composition choices, overall dependency review and additional
live-service/persistence acceptance tests remain. Regenerate the measured graph
from the exact candidate; target diagrams are not measured dependency evidence.
