# Domain execution and Runtime ownership

Agent, MultiAgent and [Workflow](r8-unit13.md) decide when to admit work,
how to interpret an outcome and which records to persist. They use Engine
to drive work and Execution to expose completion and cancellation. Engine
delivers events and calls policies through its own protocols. It does not
choose a domain or interpret a domain's records.

## Selecting the owner

| Domain | Selection | Work retained by that owner |
| --- | --- | --- |
| Agent | Construction or load binds the Agent to its ownership registry. | Parent and Tool sessions, LLM submissions, approval, cancellation and save notifications. |
| MultiAgent | Team construction and HandoffRunner creation capture the current Runtime. | Admissions, Team ownership, shutdown and cancellation submission. |
| Workflow | The builder captures the Runtime when compiling a Workflow. | Session creation, transitions, signal delivery and completion. |

The private environments have one implementation per domain. Direct
construction replaces the default provider and its base class. The public
entry points and stored formats are unchanged. Application defaults for
persistence, context and output parsing remain in composition.

## Admission and observation

An Agent or Team lookup uses the existing Runtime and existing registry.
It returns no owner if either is absent. It must not create a replacement.
Changing the default Runtime does not transfer live work. For example,
approval of a suspended Agent continues on the original Runtime. A stale
Team rejects new work.

Agent execution owns session construction and save notification routing.
Tool execution builds its child session with the supplied EventLoop.
Transition decisions remain testable without a running Runtime. The stream
event value is independent of API loading and registry construction.

## Invocation during shutdown

Invocation has its own composition point. It captures one Runtime per
parent and supplies a session factory, a submission backend and a timer
callback. An admitted parent can receive its start event after shutdown
has begun. During stopping it still needs to register its deadline even
though the ordinary submission path rejects new work. Using the captured
Runtime's internal timer queue preserves this guarantee without exposing
Runtime selection to Invocation or Execution.

## Verification

The graph checks inspect each Ruby and RBS use of Engine. Syntax checks
also cover local builders, shutdown registration and pool configuration.
The environment contract tests and the approval, Team, Workflow and
offload integration tests exercise ownership across Runtime changes and
shutdown. See [architecture checks](../../tools/architecture/README.md).
