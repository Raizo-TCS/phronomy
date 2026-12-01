-------------------- MODULE SynchronousParticipant --------------------
EXTENDS Naturals, FiniteSets

CONSTANTS Operation, TerminalKind, Fault, Readable, ScopeMode, Submission,
          Notification, ReturnWorker, FreshObserver, FreshAction,
          CancelObserver, ParentCancellation, DomainDrift, AuthorityDrift,
          Sessionless, TruthfulEvidence, AtomicStore, Bug

VARIABLES op, outcome, context, call, worker, store, proof, owner, observers, facts
vars == <<op, outcome, context, call, worker, store, proof, owner, observers, facts>>
Operations == {"provider", "tool", "terminal"}
TerminalKinds == {"final", "coordination_wait", "approval_wait", "handed_off"}
Contexts == {"none", "foreign_thread", "wrong_scope", "nested"}
Pre == [revision |-> 0, hold |-> FALSE]
Post == [revision |-> 1, hold |-> TRUE]
ClosedObservers == {"failed", "cancelled", "confirmed"}

Init ==
 /\ op \in IF Operation = "any" THEN Operations ELSE {Operation}
 /\ outcome \in IF TerminalKind = "any" THEN TerminalKinds ELSE {TerminalKind}
 /\ context \in [scope : IF ScopeMode = "any" THEN Contexts ELSE {ScopeMode},
                  sessionless : IF Sessionless /\ op = "terminal" THEN BOOLEAN ELSE {FALSE},
                  sameAgent : {TRUE}, sameCoordinator : {TRUE}, sameToken : {TRUE},
                  newSession : {FALSE}, livePreOrPost : {TRUE}, drifted : {FALSE}]
 /\ call = [phase |-> "unused", active |-> FALSE, closed |-> FALSE,
             prepared |-> FALSE, used |-> FALSE, callbacks |-> 0, writes |-> 0,
             lateAttempt |-> FALSE, lateRejected |-> FALSE]
 /\ worker \in [phase : {"new"}, admission : {"none"}, physical : {FALSE},
      result : {"none"}, confirmation : {"none"}, notification : {"none"},
      submissions : {0}, selected : IF Submission = "any" THEN {"accepted", "refused", "unknown"} ELSE {Submission},
      accepted : BOOLEAN, firstRetry : {FALSE}]
 /\ store = Pre
 /\ proof = [before |-> Pre, after |-> Pre, captured |-> FALSE]
 /\ owner = [state |-> "held", controls |-> TRUE, command |-> TRUE,
      semantic |-> "original", transferReceipt |-> "original_receipt",
      applied |-> 0, continuation |-> FALSE, continuationCount |-> 0,
      notPreparedTransfer |-> FALSE]
 /\ observers = [original |-> "waiting", closedAs |-> "none", fresh |-> "idle",
      freshStarted |-> FALSE, freshAction |-> FreshAction]
 /\ facts = [validWrites |-> TRUE, validContext |-> TRUE, exactConfirmations |-> TRUE,
      applyAuthority |-> TRUE, atomicPublication |-> TRUE,
      domainChanged |-> FALSE, checked |-> FALSE, parentCancelled |-> FALSE,
      replayed |-> FALSE, noProofSeen |-> FALSE, lateSuccess |-> FALSE,
      semanticCaptured |-> FALSE, outerSettled |-> FALSE, dispatchAfterCancellation |-> FALSE]

IsDispatch == op \in {"provider", "tool"}
WriteContext == context.scope \in {"none", "nested"}
PublishScope == context.scope # "nested"
CurrentOwner == context.sameAgent /\ context.sameCoordinator /\ context.sameToken /\
                (~context.sessionless \/ (~context.newSession /\ context.livePreOrPost))
ClosedAs(result) == IF observers.closedAs = "none" /\ result \in ClosedObservers
                    THEN result ELSE observers.closedAs
KeepClosed(result) == IF observers.original \in ClosedObservers THEN observers.original ELSE result

Submit ==
 /\ worker.phase = "new"
 /\ worker' = [worker EXCEPT !.phase = IF worker.selected = "refused" THEN "refused" ELSE "submitted",
      !.admission = IF worker.selected = "refused" THEN "not_admitted" ELSE worker.selected,
      !.accepted = IF worker.selected = "unknown" THEN worker.accepted ELSE worker.selected = "accepted",
      !.physical = worker.selected = "refused", !.submissions = 1]
 /\ IF worker.selected \in {"refused", "unknown"}
      THEN /\ observers' = [observers EXCEPT !.original = "failed", !.closedAs = "failed"]
           /\ owner' = [owner EXCEPT !.state = "retained"]
      ELSE /\ UNCHANGED <<observers, owner>>
 /\ UNCHANGED <<op, outcome, context, call, store, proof, facts>>

EnterCallback ==
 /\ worker.phase = "submitted" /\ worker.accepted /\ call.callbacks = 0
 /\ call' = [call EXCEPT !.phase = "active", !.active = TRUE,
              !.callbacks = @ + 1]
 /\ worker' = [worker EXCEPT !.phase = "running"]
 /\ UNCHANGED <<op, outcome, context, store, proof, owner, observers, facts>>

Prepare ==
 /\ call.phase = "active"
 /\ IF Fault = "refuse" \/ (~WriteContext /\ Bug # "cross_context")
      THEN /\ call' = [call EXCEPT !.phase = "closed", !.active = FALSE, !.closed = TRUE]
           /\ worker' = [worker EXCEPT !.result = "error", !.confirmation = "unknown"]
           /\ UNCHANGED proof
      ELSE /\ call' = [call EXCEPT !.phase = "prepared", !.prepared = TRUE]
           /\ proof' = [proof EXCEPT !.before = store]
           /\ UNCHANGED worker
 /\ UNCHANGED <<op, outcome, context, store, owner, observers, facts>>

Commit ==
 /\ call.phase = "prepared" \/ (Bug = "twice_commit" /\ call.phase = "written" /\ call.writes = 1)
 /\ call.active /\ (~call.used \/ Bug = "twice_commit")
 /\ LET after == IF call.writes = 0 THEN Post ELSE [Post EXCEPT !.revision = 2]
        nextStore == IF context.scope = "nested" THEN Pre ELSE IF Fault = "pre" THEN
           IF AtomicStore THEN Pre ELSE [Post EXCEPT !.hold = FALSE]
           ELSE after
    IN /\ store' = nextStore
       /\ proof' = [proof EXCEPT !.after = after, !.captured = TRUE]
       /\ facts' = [facts EXCEPT !.validWrites = @ /\ call.active,
              !.validContext = @ /\ WriteContext,
              !.atomicPublication = @ /\ (AtomicStore \/ Fault # "pre"),
              !.semanticCaptured = TRUE]
 /\ call' = [call EXCEPT !.phase = "written", !.used = TRUE, !.writes = @ + 1]
 /\ UNCHANGED <<op, outcome, context, worker, owner, observers>>

FinishWrite ==
 /\ call.phase = "written"
 /\ IF Fault = "none" /\ PublishScope
      THEN /\ call' = [call EXCEPT !.phase = "closed", !.active = FALSE, !.closed = TRUE]
           /\ worker' = [worker EXCEPT !.result = "success", !.confirmation = "post"]
      ELSE IF ~PublishScope
        THEN /\ call' = [call EXCEPT !.phase = "closed", !.active = FALSE, !.closed = TRUE]
             /\ worker' = [worker EXCEPT !.result = "error", !.confirmation = "unknown"]
        ELSE /\ call' = [call EXCEPT !.phase = "readback"]
             /\ UNCHANGED worker
 /\ UNCHANGED <<op, outcome, context, store, proof, owner, observers, facts>>

ChangeDomain ==
 /\ DomainDrift /\ ~facts.domainChanged /\ call.phase = "readback" /\ store.revision = 1
 /\ store' = [store EXCEPT !.hold = FALSE]
 /\ facts' = [facts EXCEPT !.domainChanged = TRUE]
 /\ UNCHANGED <<op, outcome, context, call, worker, proof, owner, observers>>

ReadBack ==
 /\ call.phase = "readback"
 /\ LET observed == IF TruthfulEvidence THEN store ELSE Post
        expected == IF Bug = "aliased_snapshot" THEN [proof.after EXCEPT !.hold = observed.hold] ELSE proof.after
        exact == Readable /\ observed = expected
        confirmed == IF Bug = "unknown_as_post" THEN TRUE ELSE
          IF Bug = "partial_footprint" THEN Readable /\ observed.revision = proof.after.revision ELSE exact
        disposition == IF confirmed THEN "post" ELSE IF Readable /\ observed = proof.before THEN "pre" ELSE "unknown"
    IN /\ worker' = [worker EXCEPT !.result = IF confirmed THEN "success" ELSE "error",
                     !.confirmation = disposition]
       /\ facts' = [facts EXCEPT !.checked = TRUE,
            !.exactConfirmations = @ /\ (~confirmed \/ (Readable /\ store = proof.after))]
 /\ call' = [call EXCEPT !.phase = "closed", !.active = FALSE, !.closed = TRUE]
 /\ UNCHANGED <<op, outcome, context, store, proof, owner, observers>>

LateUse ==
 /\ call.closed /\ ~call.lateAttempt
 /\ IF Bug = "late_use" /\ ~call.prepared
      THEN /\ store' = Post
           /\ call' = [call EXCEPT !.lateAttempt = TRUE, !.writes = @ + 1]
           /\ facts' = [facts EXCEPT !.validWrites = FALSE]
      ELSE /\ call' = [call EXCEPT !.lateAttempt = TRUE, !.lateRejected = TRUE]
           /\ UNCHANGED <<store, facts>>
 /\ UNCHANGED <<op, outcome, context, worker, proof, owner, observers>>

PhysicalReturn ==
 /\ ReturnWorker /\ worker.phase = "running" /\ call.closed /\ ~worker.physical
 /\ worker' = [worker EXCEPT !.phase = "returned", !.physical = TRUE, !.notification = "queued"]
 /\ UNCHANGED <<op, outcome, context, call, store, proof, owner, observers, facts>>

Notify ==
 /\ worker.notification = "queued" /\ Notification # "silent"
 /\ worker' = [worker EXCEPT !.notification = Notification]
 /\ IF Notification = "refused"
      THEN /\ observers' = [observers EXCEPT !.original = KeepClosed("failed"), !.closedAs = ClosedAs(KeepClosed("failed"))]
           /\ owner' = [owner EXCEPT !.state = "retained"]
      ELSE /\ UNCHANGED <<observers, owner>>
 /\ UNCHANGED <<op, outcome, context, call, store, proof, facts>>

(* Publication applies one positively confirmed result. The normal immediate
   dispatch path assumes domain authority stays valid until continuation.
   A fresh generic dispatch observer has no private current-domain proof. *)
ApplyConfirmed ==
 /\ worker.physical /\ worker.result = "success" /\ worker.confirmation = "post"
 /\ owner.applied = 0 /\ owner.state \in {"held", "retained"}
 /\ worker.notification = "delivered" \/ observers.fresh = "waiting"
 /\ CurrentOwner \/ Bug = "cross_context"
 /\ PublishScope \/ Bug = "cross_context"
 /\ (~IsDispatch \/ observers.original = "waiting") \/ Bug = "participant_replay"
 /\ owner' = [owner EXCEPT !.applied = 1,
      !.state = IF IsDispatch \/ outcome \in {"coordination_wait", "approval_wait", "handed_off"}
                  THEN "transferred" ELSE "released",
      !.continuation = IsDispatch /\ ~facts.parentCancelled,
      !.continuationCount = IF IsDispatch /\ ~facts.parentCancelled THEN @ + 1 ELSE @]
 /\ LET observed == IF IsDispatch \/ outcome \in {"coordination_wait", "approval_wait"} THEN "continuing" ELSE "confirmed"
        original == KeepClosed(observed)
    IN observers' = [observers EXCEPT !.original = original,
       !.closedAs = ClosedAs(original), !.fresh = IF @ = "waiting" THEN "applied" ELSE @]
 /\ facts' = [facts EXCEPT !.applyAuthority = @ /\ CurrentOwner /\ PublishScope /\
      (~IsDispatch \/ observers.original = "waiting"),
      !.lateSuccess = @ \/ (op = "terminal" /\ observers.original \in ClosedObservers),
      !.dispatchAfterCancellation = @ \/ (IsDispatch /\ facts.parentCancelled /\
        owner'.continuationCount > owner.continuationCount)]
 /\ worker' = [worker EXCEPT !.notification = "consumed"]
 /\ UNCHANGED <<op, outcome, context, call, store, proof>>

RetainFailure ==
 /\ worker.physical /\ worker.notification = "delivered" /\ owner.applied = 0
 /\ worker.result = "error" \/ ~CurrentOwner \/ ~PublishScope \/
      (IsDispatch /\ observers.original \in ClosedObservers)
 /\ owner' = [owner EXCEPT
      !.state = IF Bug = "drop_custody" /\ op = "terminal" THEN "released" ELSE "retained",
      !.controls = IF Bug = "close_controls" THEN FALSE ELSE @]
 /\ LET original == IF Bug = "observer_never_settled" /\ IsDispatch THEN observers.original ELSE KeepClosed("failed")
    IN observers' = [observers EXCEPT !.original = original, !.closedAs = ClosedAs(original)]
 /\ worker' = [worker EXCEPT !.notification = "consumed"]
 /\ facts' = [facts EXCEPT !.noProofSeen = TRUE]
 /\ UNCHANGED <<op, outcome, context, call, store, proof>>

NoEntryTransfer ==
 /\ IsDispatch /\ worker.phase = "refused" /\ worker.admission = "not_admitted"
 /\ call.callbacks = 0 /\ owner.state = "retained"
 /\ CurrentOwner
 /\ owner' = [owner EXCEPT !.state = "transferred", !.notPreparedTransfer = TRUE]
 /\ UNCHANGED <<op, outcome, context, call, worker, store, proof, observers, facts>>

StartFresh ==
 /\ FreshObserver /\ ~observers.freshStarted /\ observers.original \in ClosedObservers
 /\ observers' = [observers EXCEPT !.freshStarted = TRUE, !.fresh = "waiting"]
 /\ UNCHANGED <<op, outcome, context, call, worker, store, proof, owner, facts>>

RetryFirstOutcomeSubmission ==
 /\ observers.fresh = "waiting" /\ observers.freshAction = "retry_submission"
 /\ op = "terminal" /\ worker.admission = "not_admitted" /\ worker.submissions = 1
 /\ call.callbacks = 0 /\ ~worker.firstRetry
 /\ CurrentOwner
 /\ worker' = [worker EXCEPT !.phase = "submitted", !.admission = "accepted",
      !.accepted = TRUE, !.physical = FALSE, !.submissions = 2, !.firstRetry = TRUE]
 /\ UNCHANGED <<op, outcome, context, call, store, proof, owner, observers, facts>>

UnavailableObservation ==
 /\ observers.fresh = "waiting"
 /\ ~(op = "terminal" /\ observers.freshAction = "retry_submission" /\
       worker.admission = "not_admitted" /\ worker.submissions = 1 /\ CurrentOwner)
 /\ ~(worker.physical /\ worker.result = "success" /\ worker.confirmation = "post" /\
       CurrentOwner /\ PublishScope /\ op = "terminal")
 /\ observers' = [observers EXCEPT !.fresh = IF owner.applied = 1 THEN "applied" ELSE "unavailable"]
 /\ facts' = [facts EXCEPT !.noProofSeen = @ \/ owner.applied = 0]
 /\ UNCHANGED <<op, outcome, context, call, worker, store, proof, owner>>

ReplayParticipant ==
 /\ Bug = "participant_replay" /\ observers.fresh = "waiting"
 /\ call.callbacks = 1 /\ call.closed /\ worker.physical /\ worker.result = "error"
 /\ call' = [call EXCEPT !.callbacks = 2]
 /\ facts' = [facts EXCEPT !.replayed = TRUE]
 /\ UNCHANGED <<op, outcome, context, worker, store, proof, owner, observers>>

CancelObservation ==
 /\ CancelObserver /\ observers.original = "waiting"
 /\ observers' = [observers EXCEPT !.original = "cancelled", !.closedAs = "cancelled"]
 /\ owner' = [owner EXCEPT !.state = IF Bug = "observer_release" THEN "released" ELSE @,
                !.controls = IF Bug = "close_controls" THEN FALSE ELSE @]
 /\ UNCHANGED <<op, outcome, context, call, worker, store, proof, facts>>

CancelParent ==
 /\ ParentCancellation /\ ~facts.parentCancelled
 /\ facts' = [facts EXCEPT !.parentCancelled = TRUE]
 /\ UNCHANGED <<op, outcome, context, call, worker, store, proof, owner, observers>>

ChangeAuthority ==
 /\ AuthorityDrift /\ ~context.drifted /\ worker.physical /\ owner.applied = 0
 /\ context' \in {[context EXCEPT !.sameAgent = FALSE, !.drifted = TRUE],
                   [context EXCEPT !.sameCoordinator = FALSE, !.drifted = TRUE],
                   [context EXCEPT !.sameToken = FALSE, !.drifted = TRUE]} \cup
                 IF context.sessionless THEN {[context EXCEPT !.newSession = TRUE, !.drifted = TRUE],
                                              [context EXCEPT !.livePreOrPost = FALSE, !.drifted = TRUE]} ELSE {}
 /\ UNCHANGED <<op, outcome, call, worker, store, proof, owner, observers, facts>>

(* A nested callback may leave provisional writes. Its external outer caller
   later commits or rolls back; neither outcome grants Agent publication here. *)
OuterDecision ==
 /\ context.scope = "nested" /\ call.closed /\ ~facts.outerSettled
 /\ store' \in {Pre, Post}
 /\ facts' = [facts EXCEPT !.outerSettled = TRUE]
 /\ UNCHANGED <<op, outcome, context, call, worker, proof, owner, observers>>

EarlyRelease ==
 /\ Bug = "early_physical_release" /\ worker.phase = "running" /\ ~worker.physical
 /\ owner.state \in {"held", "retained"}
 /\ owner' = [owner EXCEPT !.state = "released"]
 /\ UNCHANGED <<op, outcome, context, call, worker, store, proof, observers, facts>>

Next == Submit \/ EnterCallback \/ Prepare \/ Commit \/ FinishWrite \/ ChangeDomain \/
 ReadBack \/ LateUse \/ PhysicalReturn \/ Notify \/ ApplyConfirmed \/ RetainFailure \/
 NoEntryTransfer \/ StartFresh \/ RetryFirstOutcomeSubmission \/ UnavailableObservation \/
 ReplayParticipant \/ CancelObservation \/ CancelParent \/ ChangeAuthority \/ OuterDecision \/ EarlyRelease
Spec == Init /\ [][Next]_vars
ProgressSpec == Spec /\ WF_vars(Submit) /\ WF_vars(EnterCallback) /\ WF_vars(Prepare) /\
 WF_vars(Commit) /\ WF_vars(FinishWrite) /\ WF_vars(ReadBack) /\ WF_vars(PhysicalReturn) /\
 WF_vars(Notify) /\ WF_vars(ApplyConfirmed) /\ WF_vars(RetainFailure) /\ WF_vars(NoEntryTransfer) /\
 WF_vars(StartFresh) /\ WF_vars(RetryFirstOutcomeSubmission) /\ WF_vars(UnavailableObservation)

TypeOK == op \in Operations /\ outcome \in TerminalKinds /\ call.callbacks \in 0..2 /\
 call.writes \in 0..2 /\ worker.submissions \in 0..2 /\ owner.applied \in 0..1 /\
 owner.continuationCount \in 0..1 /\ store.revision \in 0..2
ActiveCallWrites == facts.validWrites
OriginalContext == facts.validContext /\ facts.applyAuthority
OneCommit == call.writes <= 1
NoParticipantReplay == call.callbacks <= 1 /\ ~facts.replayed
ExactConfirmation == facts.exactConfirmations
AtomicPublication == facts.atomicPublication
AcceptedCustody == owner.state \in {"released", "transferred"} => owner.applied = 1 \/ owner.notPreparedTransfer
PhysicalCustody == owner.state \in {"released", "transferred"} => worker.physical
OriginalControls == owner.state \in {"held", "retained"} => owner.controls /\ owner.command /\
 owner.semantic = "original" /\ owner.transferReceipt = "original_receipt"
ClosedOriginal == observers.closedAs = "none" \/ observers.original = observers.closedAs
FreshUnsupported == observers.fresh = "applied" => owner.applied = 1
OneApplication == owner.applied <= 1 /\ owner.continuationCount <= 1
CancelledBeforeDispatch == ~facts.dispatchAfterCancellation
Safety == ActiveCallWrites /\ OriginalContext /\ OneCommit /\ NoParticipantReplay /\
 ExactConfirmation /\ AtomicPublication /\ AcceptedCustody /\ PhysicalCustody /\ OriginalControls /\
 ClosedOriginal /\ FreshUnsupported /\ OneApplication /\ CancelledBeforeDispatch
EventuallyApplied == <> (owner.applied = 1)
EventuallyObservationClosed == <> (observers.original \in ClosedObservers)
NeverRetainedFailure == ~(observers.original = "failed" /\ owner.state = "retained" /\ worker.physical)
NeverSavedUnconfirmed == ~(store = Post /\ observers.original = "failed" /\ owner.state = "retained")
NeverLateRejected == ~call.lateRejected
NeverUnsupportedObservation == ~(observers.fresh = "unavailable" /\ call.callbacks = 1 /\ owner.state = "retained")
=============================================================================
