# ADR-068: Agent owns Tool child progress; Tool owns its operation protocol

Status: accepted, revised to separate Tool dispatch from submission policy. Extends
[067-agent-progress-and-engine-connection](067-agent-progress-and-engine-connection.md)
to Tool children and refines the operation boundary in
[066-llm-and-tool-operation-contracts](066-llm-and-tool-operation-contracts.md).

## Decision

Keep Tool child transitions, approval waiting, dispatch eligibility, outcome
application and parent notification in C04. Use one ordered transition definition
for both concrete FSM construction and source admission. Move FSMSession and
state_machines construction into Agent runtime_binding. Pass the original Agent
execution environment explicitly to child authorization and execution.

C06 owns Tool operation dispatch, execution-mode validation, the completion
protocol and result adaptation. The public `Tool::Operation.call_async` and
Agent's internal invocation share `Tool::Operation::Dispatch.call`. This
revises the earlier requirement that Agent use the public entry point.
Agent keeps the invocation identity in the configuration for framework-owned
operations. C06 alone selects the implementation of `call_async` and calls
`ToolExecutor` when needed.

Agent supplies a block that submits work through its original execution
environment with `admission: :immediate` and the original cancellation token.
Only standard offloaded work uses that block. Cooperative work runs inline.
Custom `Tool#call_async` overrides keep their public signature and own their
execution mechanism. The returned handle remains the one Agent supervises.

## Reason

The previous builder mixed Agent rules with concrete connections and duplicated
transition definitions. Agent also selected Tool implementation paths in both
invocation and result binding. Moving whole classes to an adapter or assigning
all Tool-related progress to C06 would preserve or misplace those responsibilities.

Routing internal work through the public submitter protocol also made Agent
express its admission decision as a pool keyword. The environment translated
it to an Execution policy and Engine translated it back. A submission block
keeps the decision with Agent and leaves the pool translation in Engine.

## Consequences

The boundary now supports independent Agent policy tests and Engine adaptation
tests. The public entry point preserves `on_full:` for external submitters.
When the Agent's offload queue is full, immediate admission fails once with
`BackpressureError`. The operation never retries on another destination.
No concrete Runtime or Agent type enters C06. Existing durable identity,
approval/recovery, causal revision and physical-quiescence guarantees remain.
No new exactly-once or in-flight version compatibility is claimed. See
[the unit 8 scope](../architecture/r8-unit8.md) and
[migration instructions](../migrations/r8-unit8.md).
