# ADR-069: Session completion and approval cancellation

Status: Accepted for the execution boundary change. Amends
[051-execution-outcome-worker-ownership](051-execution-outcome-worker-ownership.md)
and [056-workflow-terminal-policy-ownership](056-workflow-terminal-policy-ownership.md).

## Decision

Keep a managed Agent session open while the original owner saves its outcome.
Use the same ordering as a durable Workflow session. The owner applies a saved
outcome after session completion, or retains responsibility for recovery after
an acknowledged transfer. The session, the logical execution and the caller's
observation can each end at different times.

For example, when an Agent needs approval, the session waits for the save.
After confirmation the session closes, the Agent remains busy and the caller
can still wait for a result. Approval resumes the same execution in a new
session. Human response time does not extend the original session.

## Responsibility

| Owner | Decision or operation |
| --- | --- |
| Execution | Provide completion, observation and cancellation contracts. |
| Engine | Connect the observer before registration, route events to the original session and check the exact retirement receipt. |
| Agent | Wait for physical work, prepare the outcome, choose recovery and decide whether to publish an approval request. |
| Workflow | Classify its save, apply the segment result and control admission of its next segment. |

The environment supplies the receiver and retirement handlers at registration.
Engine calls the supplied policy without inspecting an Agent, a Workflow or a
saved record. A policy may handle an operation error before session completion.
Raw sessions, Tool sessions and ephemeral Workflows keep their immediate paths.

## Failure and ownership

A rejected notification does not determine whether a write committed. Retain
the original owner and its evidence. A lost acknowledgement can be confirmed
only for the same session and retirement object. Until confirmation, recovery
must not replace the owner or publish its result. Shutdown alone supplies no
proof of a save or a transfer.

When recovery is required, the original caller receives the appropriate recovery
error once. Later reconciliation reports a separate receipt. An Agent may have
already called a provider or a Tool, so even a proven rollback of the outcome
write does not authorize another invocation. A Workflow retains its existing
rules for known save failure and uncertain outcomes.

## Approval and cancellation

The Agent checks the durable cancellation record on the worker after saving
a standalone wait. Its serial owner also remembers cancellation independently
of any caller token. If either check observes cancellation before publication,
the owner suppresses both approval notifications and starts cancellation.
A notification already delivered cannot be withdrawn. A subsequent signal
cancels the installed wait without requiring a human response.

An explicit cancellation of an uncertain first standalone wait is a separate
transition. The worker verifies the guarded pre-state or post-state with only
the cancellation marker changed. A prior approval decision, another update,
ambiguous evidence or a different owner precludes this transition. See
[Agent outcome recovery](../architecture/agent-terminal-recovery.md#standalone-approval-waits).

## Verification

The Agent and Workflow recovery specs exercise held saves, delivery refusal,
lost acknowledgements and shutdown. The approval resume integration spec
checks the public cancellation path. The tests synchronize on observed events
and keep provider, Tool, notification and save counts separate.
