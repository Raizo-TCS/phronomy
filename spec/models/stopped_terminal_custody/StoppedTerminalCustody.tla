----------------------- MODULE StoppedTerminalCustody -----------------------
EXTENDS Naturals

CONSTANTS Domain, Proof, Standalone, Exact, Retirement, Interested, OtherBlocker, Loss, Bug
VARIABLE s
vars == <<s>>

Init ==
  s = [phase |-> "held", runtimeQuiet |-> FALSE, operationQuiet |-> FALSE, refreshedAck |-> FALSE,
       offered |-> "none", received |-> "none", payload |-> "none",
       lost |-> FALSE, sourceHeld |-> TRUE, discardedSession |-> "none", acknowledged |-> "none",
       basis |-> FALSE, retryDone |-> FALSE, retryBasis |-> FALSE, closedOriginal |-> TRUE, finalized |-> FALSE,
       resetRequested |-> FALSE, defaultGeneration |-> "original", resetBasis |-> FALSE, resetDone |-> FALSE]

RefreshAck ==
  /\ Domain = "workflow" /\ ~s.runtimeQuiet /\ ~s.refreshedAck
  /\ Retirement = "pendingExact" \/ (Retirement = "pendingOther" /\ Bug = "wrongRetirement")
  /\ s' = [s EXCEPT !.refreshedAck = TRUE]

FinishRuntime == /\ ~s.runtimeQuiet
                 /\ (Domain # "workflow" \/ Retirement # "pendingExact" \/ s.refreshedAck)
                 /\ s' = [s EXCEPT !.runtimeQuiet = TRUE]
FinishOperation == /\ ~s.operationQuiet /\ s' = [s EXCEPT !.operationQuiet = TRUE]

RetryAllowed == Domain = "agent" /\ Proof = "preRetry" /\ Standalone /\ Exact
                /\ s.runtimeQuiet /\ s.operationQuiet
RetryPre ==
  /\ s.phase = "held" /\ ~s.retryDone /\ Interested /\ Proof = "preRetry"
  /\ RetryAllowed \/ Bug = "unguardedRetry"
  /\ s' = [s EXCEPT !.retryDone = TRUE, !.retryBasis = RetryAllowed]

Settlement == Proof = "post" \/ s.retryDone \/ (Domain = "workflow" /\ Proof = "pre")
Retired == Domain # "workflow" \/ Retirement \in {"ack", "trackedSession"} \/ s.refreshedAck
SourceEligible == Standalone /\ Exact /\ Settlement /\ Retired /\ s.runtimeQuiet /\ s.operationQuiet
Result == IF Proof = "pre" THEN "failedBeforeSave" ELSE "provedTerminal"
CanOffer ==
  /\ Standalone \/ Bug = "nested"
  /\ Exact \/ Bug = "identity"
  /\ Settlement \/ Bug = "guess"
  /\ Retired \/ Bug = "unmatchedSession"
  /\ s.runtimeQuiet \/ Bug = "runtime"
  /\ s.operationQuiet \/ Bug = "worker"

Offer ==
  /\ s.phase = "held" /\ Interested /\ CanOffer
  /\ s' = [s EXCEPT !.phase = "offered", !.offered = "A", !.basis = SourceEligible]

Accept ==
  /\ s.phase = "offered"
  /\ s' = [s EXCEPT !.received = s.offered, !.payload = Result,
            !.phase = "received"]

RecoverReply ==
  /\ s.phase = "replyLost" /\ Interested
  /\ s' = [s EXCEPT !.phase = "observed"]

Confirm ==
  /\ s.phase = "received"
  /\ s' = [s EXCEPT !.acknowledged = IF Bug = "foreign" THEN "B" ELSE s.received,
            !.phase = "acknowledged"]

Release ==
  /\ s.phase = "acknowledged" \/ (Bug = "offer" /\ s.phase = "offered")
  /\ s' = [s EXCEPT !.phase = IF Loss THEN "replyLost" ELSE "observed",
            !.lost = Loss, !.sourceHeld = FALSE,
            !.discardedSession = IF Domain = "workflow" /\ Retirement = "trackedSession"
                                 THEN IF Bug = "wrongCleanup" THEN "unrelated" ELSE "original"
                                 ELSE "none"]

Finalize ==
  /\ ~s.finalized /\ ~s.sourceHeld /\ (~OtherBlocker \/ Bug = "other")
  /\ s' = [s EXCEPT !.finalized = TRUE]

RequestReset == /\ ~s.resetRequested /\ s.defaultGeneration = "original"
                /\ s' = [s EXCEPT !.resetRequested = TRUE]

OtherResetInstalls ==
  /\ s.resetRequested /\ s.finalized /\ s.defaultGeneration = "original"
  /\ s' = [s EXCEPT !.defaultGeneration = "other"]

ExplicitReset ==
  /\ ~s.resetDone
  /\ s.resetRequested \/ Bug = "implicitReset"
  /\ s.finalized \/ Bug = "earlyReset"
  /\ s.defaultGeneration = "original" \/ Bug = "foreignReset"
  /\ s' = [s EXCEPT !.resetDone = TRUE, !.defaultGeneration = "cleared",
            !.resetBasis = (s.resetRequested /\ s.finalized /\ s.defaultGeneration = "original")]

Reopen ==
  /\ Bug = "reopen" /\ ~s.sourceHeld /\ s.closedOriginal
  /\ s' = [s EXCEPT !.closedOriginal = FALSE]

Next == RefreshAck \/ FinishRuntime \/ FinishOperation \/ RetryPre \/ Offer \/ Accept \/ RecoverReply
        \/ Confirm \/ Release \/ Finalize \/ RequestReset \/ OtherResetInstalls \/ ExplicitReset \/ Reopen
Spec == Init /\ [][Next]_vars /\ WF_vars(RefreshAck) /\ WF_vars(FinishRuntime) /\ WF_vars(FinishOperation)
        /\ WF_vars(RetryPre) /\ WF_vars(Offer) /\ WF_vars(Accept) /\ WF_vars(RecoverReply)
        /\ WF_vars(Confirm) /\ WF_vars(Release) /\ WF_vars(Finalize)

TypeOK == /\ s.phase \in {"held", "offered", "replyLost", "received", "acknowledged", "observed"}
          /\ s.payload \in {"none", "failedBeforeSave", "provedTerminal"}
          /\ s.offered \in {"none", "A"} /\ s.acknowledged \in {"none", "A", "B"}
ExactRetry == s.retryDone => s.retryBasis
SupportedProof == s.offered # "none" => s.basis
ExactCustody == ~s.sourceHeld =>
                (s.offered = "A" /\ s.received = s.offered /\ s.acknowledged = s.received /\ s.payload = Result)
ExactRetirement == s.refreshedAck => Retirement = "pendingExact"
ExactSessionCleanup == s.discardedSession # "unrelated" /\
  (~s.sourceHeld /\ Domain = "workflow" /\ Retirement = "trackedSession" => s.discardedSession = "original")
IndependentRuntime == s.finalized => (~s.sourceHeld /\ ~OtherBlocker)
DefaultResetAuthority == s.resetDone => s.resetBasis
NoResetWitness == ~s.resetDone
ClosedOriginal == s.closedOriginal
Transferred == <>(~s.sourceHeld)
Finalized == <>(s.finalized)
NoLostWitness == ~s.lost
NoFailedTransferWitness == s.sourceHeld \/ s.payload # "failedBeforeSave"
NoPostTransferWitness == s.sourceHeld \/ s.payload # "provedTerminal"
=============================================================================
