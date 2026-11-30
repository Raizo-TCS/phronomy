---------------------- MODULE NativeOutcomeSelectionPrefix ----------------------
EXTENDS Naturals

CONSTANTS FaultAt, OwnerMatches, Readable, Drift, EncodingSucceeds, PermitDecision, PermitWrite, Bug
VARIABLE s
vars == <<s>>

Init ==
  s = [stage |-> "retained", observedAuthority |-> FALSE, quiet |-> FALSE, closed |-> TRUE,
       firstEpoch |-> IF FaultAt = "secondChild" THEN 0 ELSE 2,
       secondEpoch |-> 2, revision |-> 0, authorized |-> Drift \notin {"revokedPrefix", "restorable"},
       decisionCount |-> 0, encodingCount |-> 0, businessCalls |-> 1,
       selectedQuiet |-> FALSE, selectedExact |-> FALSE, selectedAuthority |-> FALSE,
       writes |-> 0, writeAllowed |-> FALSE]

Settle == /\ ~s.quiet
          /\ s' = [s EXCEPT !.quiet = TRUE]

ChangeRevision ==
  /\ ((Drift = "revision" /\ s.stage \in {"retained", "observed"}) \/ (Drift = "postRevision" /\ s.stage = "planned"))
  /\ s.revision = 0
  /\ s' = [s EXCEPT !.revision = 1]

RestoreHold ==
  /\ Drift = "restorable" /\ ~s.authorized /\ s.stage \in {"retained","observed"}
  /\ s' = [s EXCEPT !.authorized = TRUE]

RevokeWrite ==
  /\ Drift = "authority" /\ s.stage = "planned" /\ s.authorized
  /\ s' = [s EXCEPT !.authorized = FALSE]

ExactPrefix == OwnerMatches /\ s.revision = 0

ConfirmPre ==
  /\ s.stage = "retained" /\ Readable /\ s.quiet /\ ExactPrefix
  /\ s.authorized \/ Bug = "readRevokedHold"
  /\ s' = [s EXCEPT !.stage = "observed", !.observedAuthority = s.authorized]

ReadGuards ==
  /\ s.stage \in {"retained", "observed"} /\ Readable
  /\ PermitDecision \/ Bug = "implicitDecision"
  /\ s.authorized \/ Bug = "missingPrefixHold"
  /\ s.quiet \/ Bug = "early"
  /\ (OwnerMatches \/ Bug = "owner") /\ (s.revision = 0 \/ Bug = "revision")
  /\ s' = [s EXCEPT !.stage = "underGuards",
           !.firstEpoch = IF Bug = "cached" /\ s.firstEpoch = 0 THEN 0 ELSE 1,
           !.secondEpoch = 1, !.selectedAuthority = s.authorized, !.selectedQuiet = s.quiet, !.selectedExact = ExactPrefix]

Choose ==
  /\ s.stage = "underGuards"
  /\ s' = [s EXCEPT !.stage = "encoding", !.decisionCount = @ + 1,
            !.encodingCount = @ + 1, !.businessCalls = IF Bug = "business" THEN 2 ELSE @]

Encode ==
  /\ s.stage = "encoding"
  /\ s' = [s EXCEPT !.stage = IF EncodingSucceeds THEN "planned" ELSE "opaqueFailure"]

Replay ==
  /\ Bug = "replay" /\ s.stage = "opaqueFailure" /\ s.encodingCount = 1
  /\ s' = [s EXCEPT !.encodingCount = @ + 1]

GuardedWrite ==
  /\ s.stage = "planned" /\ (s.authorized \/ Bug = "revoked")
  /\ s.revision = 0 \/ Bug = "postRevision"
  /\ PermitWrite \/ Bug = "implicit"
  /\ s' = [s EXCEPT !.stage = "saved", !.writes = @ + 1,
            !.writeAllowed = (PermitWrite /\ s.authorized /\ s.revision = 0)]

Reopen ==
  /\ Bug = "reopen" /\ s.stage = "saved" /\ s.closed
  /\ s' = [s EXCEPT !.closed = FALSE]

Next == Settle \/ ConfirmPre \/ RestoreHold \/ ChangeRevision \/ RevokeWrite \/ ReadGuards \/ Choose \/ Encode
        \/ GuardedWrite \/ Replay \/ Reopen
Spec == Init /\ [][Next]_vars /\ WF_vars(Settle) /\ WF_vars(ConfirmPre) /\ WF_vars(RestoreHold) /\ WF_vars(ReadGuards)
        /\ WF_vars(Choose) /\ WF_vars(Encode) /\ WF_vars(GuardedWrite)

TypeOK == /\ s.stage \in {"retained", "observed", "underGuards", "encoding", "planned", "opaqueFailure", "saved"}
          /\ s.decisionCount \in 0..1 /\ s.encodingCount \in 0..2 /\ s.writes \in 0..1
          /\ s.firstEpoch \in 0..2 /\ s.secondEpoch \in 0..2
GuardedSelection == s.decisionCount > 0 => (s.selectedQuiet /\ s.selectedExact)
FreshChildren == s.decisionCount > 0 => (s.firstEpoch = 1 /\ s.secondEpoch = 1)
DecisionAuthority == s.decisionCount > 0 => (PermitDecision /\ s.selectedAuthority)
ObservedBefore == s.stage = "observed" => s.observedAuthority
NoReplay == s.encodingCount <= 1 /\ s.businessCalls = 1
WriteAuthority == s.writes > 0 => s.writeAllowed
ClosedOriginal == s.closed
PreObserved == <>(s.stage = "observed")
PlanReady == <>(s.stage \in {"planned", "saved"})
Saved == <>(s.stage = "saved")
NoPlanWitness == s.stage # "planned"
NoSavedWitness == s.stage # "saved"
NoHeldFailureWitness == s.stage # "opaqueFailure"
=============================================================================
