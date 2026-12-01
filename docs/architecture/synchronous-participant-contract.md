# Synchronous participant changes and retained Agent responsibility

Agent owns an accepted execution and its observations. A synchronous participant
owns the domain records that join one Agent persistence change. Sharing that
transaction does not give Agent permission to repeat the participant's business
callback, and a failed observation does not release the accepted execution.

For example, an audit participant can save a report and its audit hold in one
transaction. If the save reply and immediate readback are lost, the caller needs
a diagnostic while the original Agent keeps the report, control identity and
unresolved save responsibility. Calling the audit callback again is not a safe
way to discover what happened.

The implementation baseline is `ba0ee79c90298895e991f8b295772513c6237233`.
Contract concept v55 and foundation v48 define the responsibility boundaries.
This account describes U-06; the delivery evidence identifies the exact tested
candidate and distinguishes local validation from application acceptance. The
[complete application comparison](synchronous-participant-application.md) keeps
normal invocation, failure observation, retained resources and cleanup visible.

## One synchronous change and its evidence

A participant may mutate the Agent change only while its original synchronous
call is active, on the original thread and coordinator, using the prepared scope
once. The comparison retains independent values from each observation, so a later
read cannot modify the evidence against which it is compared.

For example, reusing a Hash for successive audit snapshots must not make a deleted
hold appear to match the originally saved hold. Likewise, a callback that failed
before preparation cannot keep its change and perform the write after returning.

`ExecutionChange#perform` establishes the active call boundary. `prepare_in`,
`commit_in`, `transfer_context` and private native preparation enforce that
boundary. A rejected nested `perform` does not end the outer call's permission.
The existing thread, coordinator, prepared-scope, watermark, revision and
single-use checks remain necessary within that boundary.

`change_evidence` returns the JSON value declared by the public SPI. Each value
is validated and detached when captured; the framework also detaches the complete
Agent footprint. Root, execution, journal, extension content, cancellation intent
and participant evidence remain part of the comparison. Cyclic or unsupported
evidence is rejected rather than retained by mutable identity. A matching Agent
revision alone does not establish the full post-state.

An inner savepoint may make provisional writes, but cannot authorize publication
or continuation. Its enclosing caller might later commit or roll back; an error
from the inner call is not proof that those provisional writes disappeared.
Immediate comparison requires the actual outer transaction and truthful,
authoritative evidence. No synchronous callback replay is introduced.

## Custody is independent of replay permission

The existing Agent dispatch and outcome owners retain an uncertain accepted
operation even when its participant has no private persistence replay adapter.
The owner closes the original observation with a typed diagnostic and provides
the existing explicit recovery observation surface. A new observation neither
reopens the old caller nor acquires additional business authority.

For example, an ordinary audit participant can leave an outcome in an unknown
state. `pending_outcome_recovery` finds the exact retained owner; a subsequent
`reconcile_outcome` or `retry_outcome` returns `unavailable` with an unsupported
proof explanation if neither complete supported proof nor a successful original
worker result is available. The participant callback and the report Tool are not
executed again, and the job remains retained.

| Boundary | Retained behavior | Permission that is not inferred |
| --- | --- | --- |
| Provider or Tool dispatch preparation | Existing `DispatchRecoveryOperation`, original command, controls, session and observer failure | A late successful worker does not authorize fresh domain continuation without current supported proof. This includes a participant with no persisted execution extension. |
| Final, failed, cancelled, waiting or handed-off outcome | Existing `OutcomeRecoveryOperation`, original semantic outcome, captured persisted observation and cancellation fact | A captured proposal or readable Agent result alone does not prove the participant transaction committed. |
| Positive refusal before a dispatch barrier | Existing `not_prepared` transition transfers the original setup failure to terminal handling | No new dispatch submission-retry API is added. |
| Positive refusal of an outcome worker | Existing `retry_outcome_submission` may submit the original worker for its first execution | Unknown submission is not refusal and cannot be resubmitted. |
| Native participant with supported complete persistence proof | Existing bounded comparison and captured-write retry | No Provider, Tool, hook, encoder or arbitrary participant callback replay. |

Normal successful dispatch retains its existing continuation. Once a continuation
has already been authorized, its existing delivery protocol remains in force.
A later request to grant new continuation must validate the participant or child
domain's current authority; a historical worker result cannot replace that check.

For outcomes, a successful worker or supported complete post-proof confirms the
save. The semantic result and the `ExecutionObservation` decoded from captured
content bytes are retained independently of replay capability. A rollback with a
captured answer is still unconfirmed. A confirmed late outcome may be applied once
under current ownership without invoking the old event listener again.

## Preserve each outcome and the original owner

The same custody rules apply across actual termination, saved waits and Source
handoff, while each keeps its own result meaning. An accepted setup failure also
needs an owner even if a live execution session could not be installed.

For example, saving an approval wait does not finish the Agent job. A Source
handoff retains its actual transfer receipt and ordinary Handoff event payload;
it does not claim the Target completed. If session installation fails, the
terminal save retains the original admission token instead of inventing a session.

The outcome owner preserves the cancellation fact captured under transaction
guards independently of a private replay proof. An approval or coordination wait
therefore does not lose a durable cancellation merely because the caller's token
has not been signalled. The original semantic exception and business result remain
separate from an observation or recovery error.

For `state_required: false`, the token stays with the EventLoop owner and does not
enter the immutable worker command. Registry retention requires the exact Agent,
coordinator, execution and admission token, plus positive absence of a live
session. Recovered preparing work passes its existing admission into this path.
Application and release recheck the same retained entry, token, live root and
journal, and physical completion. A replacement session or changed authority
prevents release. Per-invocation participant wiring is preserved through setup
failure instead of falling back to unrelated Agent-level configuration.

## Prepare an approval before choosing its outcome

An opting-in participant checks the approval display after its domain guards
and `prepare_in(scope)`, while the original outer transaction is active and
before changing its own records. `prepare_approval_in(scope)` verifies the
Agent revision and the participant's captured evidence. The framework runs
the original display projection once and uses the prepared display for the
durable request and its notification. The original Tool arguments remain the
authority for later execution.

For example, a routing review can display a warehouse label while the approved
Tool continues to receive the original destination. If the label projection
fails, the participant can retain an outstanding routing hold or explicitly
finish when its guarded records show it owns no remaining work.

| Result | Choices in the same scope |
| --- | --- |
| `:not_requested` | Continue the ordinary participant protocol. A participant already waiting for cancellation of its own work can choose that wait before calling the display projection. |
| `:ready` | Commit the original approval wait using its canonical display. |
| `:invalid` | Finish with the established display validation failure, or commit `pending: true` to retain participant work. `finishing?` reflects the validation failure. |
| `:unavailable` | Commit a wait with `pending: true`, or explicitly finish the display failure with `fail_unavailable_approval: true` once the participant has established its own completion. With neither choice, the original exception aborts the transaction and the execution is retained for observation. |

An unavailable display establishes preparation failure, independent of the
Tool's approval decision. An explicit terminal failure preserves the original
exception as its cause. A coordination wait advances only its own durable
records and keeps the job active. Neither produces an approval notification.
Separate control paths still own any unfinished participant work. A lost save
reply uses the existing guarded readback, without rerunning the projection or
the participant callback. An unsupported ambiguous save retains custody.

## Lifecycle responsibilities and synchronization

The five lifecycle viewpoints apply to these separate participants and owners.
Common execution machinery maintains trial and observation facts; each domain
still decides whether a save, continuation or release is permitted.

For example, an observer can stop waiting during a saved outcome. That closes one
observation, while the Agent still owns the accepted job and the worker still has
its own physical lifetime. None of those facts alone authorizes cleanup.

| Viewpoint | Rule enforced here |
| --- | --- |
| Admission | Preserve the original accepted execution and distinguish worker refusal from unknown admission. |
| Progress | Apply a confirmed outcome once; authorize fresh dispatch only with current domain authority. |
| Control | Preserve the original controls and captured cancellation; do not let a fresh observer replace them. |
| Observation | Close the original caller with a diagnostic and use a separate observation for later reconciliation. |
| Termination | Separate the job's result, physical completion and the release of its retained responsibility. |

C04 Agent owns the synchronous change, dispatch/outcome owners and live application.
C01 or another participant domain owns its guards and records. C07 supplies
transactions and `SaveOutcome`; C13 supplies the existing `RetainedAttempts` and
`AttemptCompletion`. No new general manager, worker, public SPI or mutex
construction site is introduced by this connection.

More phases now allocate the existing recovery owner, including its existing
mutex. That allocation increase is intentional: worker publication, task callback
facts, caller observation and EventLoop application share state. The owner and its
attempt records use the same mutex, while task calls, notification and I/O remain
outside it. Reusing a mutex is not evidence that synchronization is free or that
all surrounding locks are minimal. Whole-cohort code and allocation effects are
reported separately from the earlier common-code reduction.

## Acceptance and remaining limits

Acceptance requires actual source behavior, complete application examples and
bounded model checks to agree on lifetime, evidence, custody and publication.
Positive cases and intentionally unresolved cases have different success criteria.

For example, retaining an unsupported unknown save and returning `unavailable`
passes a custody test, but does not establish eventual job completion or successful
cleanup. A model counterexample caused by removing physical-return fairness is
evidence of that premise, not a repaired implementation defect.

The new [synchronous participant model](../../spec/models/synchronous_participant/README.md)
separates Agent custody and caller observation. Ruby tests cover invalid use,
detached evidence, generic dispatch/outcome uncertainty, late completion,
sessionless admission, saved waits and Handoff compatibility. Exact commands,
inputs, results and limits belong to the delivery evidence; this document does
not assert that every backend or future participant has been verified.

U-05 result preparation, U-01 all-path conformance, failed-Runtime administration,
process-loss recovery, unsupported domain proof and external side-effect resolution
remain separate. Truthful participant evidence, valid transaction atomicity and
the declared execution environment remain premises. No unconditional eventual
release or formal refinement proof for all Ruby behavior is claimed.
