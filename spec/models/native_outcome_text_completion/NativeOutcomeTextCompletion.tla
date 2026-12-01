---------------------- MODULE NativeOutcomeTextCompletion ----------------------
EXTENDS Naturals

CONSTANTS Subject, RevisionMatches, OriginalMatches, IndependentFact, PermitWrite, Drift, Bug
VARIABLE s
vars == <<s>>
Init ==
  s = [phase |-> "missing", quiet |-> FALSE, workerActive |-> TRUE,
       text |-> "none", validSupply |-> FALSE, prefixId |-> "original",
       bindings |-> 0, repeated |-> FALSE, suffixAttempts |-> 0, conversions |-> 1, calls |-> 1,
       revision |-> 0, writeGrant |-> FALSE, writes |-> 0, closed |-> TRUE]

Settle == /\ ~s.quiet /\ s' = [s EXCEPT !.quiet = TRUE]
EndWorker == /\ s.workerActive /\ s' = [s EXCEPT !.workerActive = FALSE]
Eligible == Subject = "plain" /\ OriginalMatches /\ RevisionMatches /\ s.quiet /\ ~s.workerActive

Supply ==
  /\ s.phase = "missing" /\ IndependentFact
  /\ Subject = "plain" \/ Bug = "kind"
  /\ OriginalMatches \/ Bug = "owner"
  /\ RevisionMatches \/ Bug = "expectedRevision"
  /\ s.quiet \/ Bug = "early"
  /\ ~s.workerActive \/ Bug = "active"
  /\ s' = [s EXCEPT !.phase = "bound", !.text = "A", !.bindings = 1, !.validSupply = Eligible,
            !.writes = IF Bug = "supplyWrites" THEN 1 ELSE @]

SameText == /\ s.phase = "bound" /\ ~s.repeated
            /\ s' = [s EXCEPT !.repeated = TRUE,
                      !.bindings = IF Bug = "duplicate" THEN @ + 1 ELSE @]

OtherText == /\ s.phase = "bound" /\ Bug = "replace" /\ s.text = "A"
             /\ s' = [s EXCEPT !.text = "B"]

Finish ==
  /\ s.phase = "bound"
  /\ s' = [s EXCEPT !.phase = "planned", !.suffixAttempts = @ + 1,
            !.conversions = IF Bug = "reconvert" THEN 2 ELSE @,
            !.prefixId = IF Bug = "regenerate" THEN "new" ELSE @]

Move == /\ Drift /\ s.phase \in {"bound", "planned"} /\ s.revision = 0
        /\ s' = [s EXCEPT !.revision = 1]

Save ==
  /\ s.phase = "planned" /\ (PermitWrite \/ Bug = "implicit")
  /\ s.revision = 0 \/ Bug = "stale"
  /\ s' = [s EXCEPT !.phase = "saved", !.writes = @ + 1,
            !.writeGrant = (PermitWrite /\ s.revision = 0)]

Next == Settle \/ EndWorker \/ Supply \/ SameText \/ OtherText \/ Finish \/ Move \/ Save
Spec == Init /\ [][Next]_vars /\ WF_vars(Settle) /\ WF_vars(EndWorker)
        /\ WF_vars(Supply) /\ WF_vars(Finish) /\ WF_vars(Save)

ValidSupply == s.text # "none" => s.validSupply
FixedText == s.text \in {"none", "A"} /\ s.bindings <= 1
Preserved == s.prefixId = "original" /\ s.suffixAttempts <= 1 /\ s.conversions = 1 /\ s.calls = 1 /\ s.closed
WriteAuthority == s.writes = 0 \/ (s.phase = "saved" /\ s.writes = 1 /\ s.writeGrant)
Prepared == <>(s.phase \in {"planned", "saved"})
Saved == <>(s.phase = "saved")
NoRepeatWitness == ~s.repeated
NoBoundWitness == s.phase # "bound"
=============================================================================
