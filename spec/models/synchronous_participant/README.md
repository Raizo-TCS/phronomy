# Synchronous participant conformance

This model separates one synchronous participant change, the Agent's accepted
execution responsibility and the original caller's observation. It checks the
limited public SPI, immediate complete save evidence and retained responsibility
when a participant does not supply a private recovery proof. Public participation
does not grant permission to replay its callback.

For example, a participant adds an accounting hold while Agent commits a result.
The reply is lost and another transaction removes the hold. Readback must reject
that divergent joint state even if the participant reuses a mutable evidence
buffer. The original caller receives a diagnostic while the Agent retains the
command, computed result and controls. Repeating the callback is not a way to
discover whether the original transaction committed.

## Roles and scope

The participant owns its domain transaction, ordered guards and truthful complete
domain evidence. Agent owns Agent writes, one-shot call lifetime, custody and
publication. The model covers one selected phase of one execution, not the entire
Agent/Team/Workflow/Handoff product.

A successful Provider-dispatch save transfers progress to the same execution;
the original `invoke` Task need not finish at that point. Its later terminal
phase can legitimately invoke a different participant change. The one-callback
bound applies separately to each phase.

The finite actors are one Agent, one participant call, one worker, one original
caller, one fresh observer and one competing domain transaction. Configurations
select Provider dispatch, Tool dispatch or a terminal outcome. Terminal variants
include final results, coordination wait, approval wait and Source handoff. The
sessionless variant starts after custody has been transferred to the outcome
owner with the exact original admission token; it does not recreate an FSM or
model every preceding initial-preparation action.

The explicit components are:

| Component | Facts retained by the model |
| --- | --- |
| Change | Active call, original thread/scope, preparation, one commit and closure |
| Store | Complete Agent revision plus participant hold; exact before/after values |
| Proof | Detached before/after capture and guarded current readback |
| Worker | Submission knowledge, actual callback entry, physical return and notification |
| Owner | Original command, semantic value, transfer receipt, controls and exact custody |
| Original caller | Waiting, continuing in another phase, confirmed, failed or cancelled |
| Fresh observer | Separate request, unavailable diagnostic or application receipt |

The caller diagram intentionally includes continuation into another phase. A
wait or handoff can discharge this save owner while the logical job or its Target
continues. The owner diagram never labels that transfer as whole-job success.

## Transition meanings

The synchronous change authorizes writes only during its original call and exact
thread/scope. Agent captures detached proof, checks the complete joint state
after ambiguous replies and keeps unsupported accepted work under its owner.

After a callback refuses before preparation, a same-thread holder of the old
change cannot later write through it. If a caller-owned outer transaction wraps
the participant, the nested change cannot publish progress; the outer caller may
later commit or roll back provisional writes, and the Agent still retains the
unconfirmed obligation.

| Abstract action | Protocol meaning |
| --- | --- |
| `EnterCallback`, `Prepare`, `Commit` | One active, original-context participant call and one Agent change |
| `FinishWrite`, `ReadBack` | Outer commit or complete immediate pre/post comparison; semantic capture alone is not proof |
| `OuterDecision` | A separate outer caller commits or rolls back nested provisional work; neither action publishes Agent continuation |
| `PhysicalReturn`, `Notify` | Physical completion and result delivery are distinct from caller cancellation |
| `ApplyConfirmed` | Apply a positively confirmed result once under current custody |
| `RetainFailure` | Close a failed observation while retaining command, result, controls and responsibility |
| `NoEntryTransfer` | Positive dispatch worker refusal transfers to terminal failure handling without entering the callback |
| `RetryFirstOutcomeSubmission` | Only a positively unadmitted outcome worker may receive its first callback execution |
| `UnavailableObservation` | An unsupported fresh request does not invent commit proof, release or replay permission |
| `ChangeAuthority` | Test changed Agent/coordinator/token and, for sessionless work, an appeared session or incompatible live pre/post state |

Dispatch has no submission-retry API. Positive dispatch refusal follows the
existing `not_prepared` transfer. A fresh generic dispatch continuation after
the original observation closed requires current domain authority/private proof;
this family gives the generic participant no such proof, so it remains
unavailable. Historical success or a captured semantic result alone is
insufficient. The normal immediate dispatch path retains the explicit premise
that domain authority remains stable between confirmation and continuation.

A late, physically finished, positively confirmed terminal result can be applied
under exact current custody without reopening the old caller. Sessionless
application additionally needs the same Agent/coordinator/execution/token,
compatible live pre-or-post facts and no appeared session. The modeled identity
record represents those checks, not an enumeration of every Ruby field.
First outcome submission and a positive no-entry transfer also require the
current owner; a refused worker does not authorize a stale owner to continue.

## Properties and expected negative results

Safety checks prevent a completed call from leaving a write right, mutable proof
from creating confirmation, and observation failure from abandoning accepted
work. Conditional progress checks concern either one authorized phase transition
or closure of a failed observation.

The aliased-snapshot mutant confirms a missing participant hold; the corrected
model does not. The unresolved-dispatch mutant leaves the original observation
pending after physical failure delivery. These are expected counterexamples to
deliberately incorrect protocols, not defects accepted in the intended protocol.

The 34 configurations contain 14 property checks, 12 deliberate mutants, 4 missing-
premise checks and 4 witnesses. `cases.json` is the complete declared inventory;
each adjacent `.cfg` must match its manifest bytes. The inventory does not imply
execution of any earlier model family.

| Property | Meaning |
| --- | --- |
| `ActiveCallWrites`, `OriginalContext`, `OneCommit` | Original synchronous lifetime, exact context and one write |
| `NoParticipantReplay` | At most one callback for the selected phase |
| `ExactConfirmation` | A confirmed readback was readable and equal to the complete captured post-state |
| `AtomicPublication` | Agent/domain changes obey the transaction premise |
| `AcceptedCustody`, `PhysicalCustody` | Release needs applied responsibility or a positive no-entry transfer, and physical quiescence |
| `OriginalControls` | Unresolved custody retains the original command, semantic facts, receipt and controls |
| `ClosedOriginal`, `FreshUnsupported` | Old observations stay closed; a fresh receipt does not fabricate application |
| `OneApplication`, `CancelledBeforeDispatch` | One continuation/application and no new dispatch after an already-observed parent cancellation |
| `EventuallyApplied` | The configured confirmed phase progresses under return/delivery fairness |
| `EventuallyObservationClosed` | The configured failed or terminal observation closes under return/delivery fairness |

The missing-premise configurations remove truthful complete evidence, atomic
storage, eventual physical return or eventual delivery/positive refusal. A
participant can lie about its state; the framework cannot prove its domain
evidence truthful merely by copying it. A worker that never returns or a
notification channel that silently loses every result cannot support a general
completion promise. Positive notification refusal remains distinct from silent
loss and is handled as a retained diagnostic.

The witnesses demonstrate a failed caller with retained custody, a saved but
unconfirmed result, rejected late change use and a fresh unsupported observation.
Witness configurations intentionally violate a `Never...` invariant to exhibit
the named reachable state. They are not additional safety proofs.
The callback-replay mutant specifically checks re-entry of a terminal callback;
the cross-context mutant specifically checks a foreign-thread write. They do
not separately demonstrate every rejected dispatch or session replacement case.

## Correspondence and limits

The model assigns each abstract decision to its existing implementation owner.
This correspondence bounds the claim; Runtime tests and source review still
need to verify the concrete scheduling, identity and transaction mechanics.

`ExecutionChange` performs the call-lifetime and detached-evidence checks.
`DispatchRecoveryOperation` and `OutcomeRecoveryOperation` retain phase custody
using shared `RetainedAttempts` and completion machinery. The participant's
private proof capability governs replay, independently of original custody.
`ExecutionOutcomeCommitter` preserves the computed observation separately from
replay evidence. `ExecutionRegistry` checks admission/session ownership, and
`ExecutionCoordinator` applies the confirmed transition and settles observations.
`Persistence::SaveOutcome` supplies the complete pre/post classification.

| Model boundary | Concrete responsibility |
| --- | --- |
| Active call and detached joint proof | `ExecutionChange#perform`, `#prepare_in`, `#commit_in`, `#snapshot` and `#perform_once` |
| Dispatch custody independent of private proof | `ExecutionCoordinator#retained_dispatch_eligible?` and `DispatchRecoveryOperation#observe_on_owner` |
| Computed outcome separate from confirmation | `ExecutionOutcomeCommitter#commit_outcome` and `OutcomeRecoveryOperation#capture_observation` |
| Retained outcome, first submission and late physical result | `OutcomeRecoveryOperation#observe_on_owner`, `#begin_submission_retry` and `#deliver_initial` |
| Exact current session or original sessionless admission | `ExecutionRegistry#retain_terminal_operation`, `#owns_terminal_operation?` and `#agent_execution_admission_token` |
| Apply or transfer once under current live facts | `ExecutionCoordinator#apply_retained_outcome_on_event_loop` and `#apply_retained_sessionless_outcome` |

No participant policy moves into Persistence. The model introduces no runtime
manager or mutex. C04 owns the Agent protocol, C01 owns Handoff/native decisions,
C07 owns neutral persistence facts, and C13 supplies shared attempt mechanics.
Current Contract diagram validity is assessed from the implementation dependency
review, not inferred solely from this model.

The comparison footprint is reduced to Agent revision and one participant hold.
Real inputs also include binding, coordinator, journal, execution, content and
cancellation evidence. The current-owner record abstracts exact identity and
compatible live state; truthfulness, ordered guard exclusion and atomicity are
explicit premises. The normal immediate dispatch authority-stability premise
is retained rather than silently replaced by a distributed fence.
The cancellation action checks the ordering of cancellation and new dispatch.
It does not separately model the durable cancellation-ledger capture on an
approval wait; concrete regression tests must verify that evidence path.

The model does not prove Ruby refinement, scheduler implementation, deadlock
freedom, arbitrary callback replay, all historical executions, stopped-Runtime
administration or the production backend/transport matrix. An unsupported
entered callback can correctly remain retained indefinitely. U06 acceptance
must not be described as eventual resolution for every participant, U01 closure
or whole G3 completion.

## Running and viewing

The runner records each exact input and complete TLC log outside the source tree.
It matches the declared diagnostic, so expected mutants, witnesses and missing
premises remain distinguishable from unexpected failures.

For an installed pinned JAR, run all 34 settings with:

```sh
python3 spec/models/synchronous_participant/run_checks.py \
  --jar "$TLA2TOOLS_JAR" \
  --output /tmp/phronomy-synchronous-participant-model
```

The required JAR SHA-256 is
`936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88`.
Use `--case CASE_ID` for a named subset; it is not a full-family run. The runner
checks that source inputs did not change during execution and preserves Java
version, effective commands, configuration/module/log hashes and state counts.

Regenerate both separate state views with `python3
spec/models/synchronous_participant/render_diagrams.py`. The SVGs use distinct
`spi-owner-` and `spi-caller-` ID prefixes so they can be embedded together with
other state diagrams.
