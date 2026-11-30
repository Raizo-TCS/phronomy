--------------------------- MODULE McpTransportCleanup ---------------------------
EXTENDS Naturals, FiniteSets

CONSTANTS Generations, Capacity, CloseResult, AllowClaim, AllowReturn,
          AllowRecipient, Bug
G == 1..Generations
Receivers == {1, 2}
Live == {"reserved", "open", "queued", "closing", "failed"}
Phases == Live \cup {"unused", "buildFailed", "closed", "transferred"}

VARIABLES entries, draining, lateAdmission
vars == <<entries, draining, lateAdmission>>

EmptyEntry ==
  [phase |-> "unused", retained |-> FALSE, claims |-> 0,
   request |-> "none", calls |-> 0, primary |-> FALSE, cleanupError |-> FALSE,
   offered |-> 0, accepted |-> 0, receiptGen |-> 0, receiptPrimary |-> FALSE,
   receiptError |-> FALSE, issues |-> 0]

Init == /\ entries = [g \in G |-> EmptyEntry]
        /\ draining = FALSE
        /\ lateAdmission = FALSE

Held == {g \in G : entries[g].retained}

Reserve(g) ==
  /\ entries[g].phase = "unused"
  /\ \A earlier \in 1..(g - 1) : entries[earlier].phase # "unused"
  /\ ~draining \/ Bug = "admitAfterDrain"
  /\ Cardinality(Held) < Capacity \/ Bug = "exceedCapacity"
  /\ entries' = [entries EXCEPT ![g].phase = "reserved", ![g].retained = TRUE]
  /\ lateAdmission' = (lateAdmission \/ draining)
  /\ UNCHANGED draining

Build(g, ok) ==
  /\ entries[g].phase = "reserved"
  /\ entries' = [entries EXCEPT ![g].phase = IF ok THEN "open" ELSE "buildFailed",
                                  ![g].retained = ok]
  /\ UNCHANGED <<draining, lateAdmission>>

Business(g, result) ==
  /\ ~draining /\ entries[g].phase = "open" /\ entries[g].request = "none"
  /\ entries' = [entries EXCEPT ![g].request = result, ![g].calls = @ + 1]
  /\ UNCHANGED <<draining, lateAdmission>>

Detach(g, primary) ==
  /\ entries[g].phase = "open"
  /\ entries[g].request = "cancelled" => primary
  /\ entries' = [entries EXCEPT ![g].phase = "queued", ![g].primary = primary]
  /\ UNCHANGED <<draining, lateAdmission>>

Claim(g) ==
  /\ AllowClaim
  /\ entries[g].phase = "queued"
       \/ (Bug = "doubleClaim" /\ entries[g].phase = "closing" /\ entries[g].claims = 1)
  /\ entries' = [entries EXCEPT ![g].phase = "closing", ![g].claims = @ + 1,
                                  ![g].calls = IF Bug = "repeatBusiness" /\ entries[g].request # "none" THEN @ + 1 ELSE @]
  /\ UNCHANGED <<draining, lateAdmission>>

ReturnClose(g, ok) ==
  /\ AllowReturn /\ entries[g].phase = "closing"
  /\ CloseResult = "either" \/ ok = (CloseResult = "success")
  /\ entries' = [entries EXCEPT ![g].phase = IF ok THEN "closed" ELSE "failed",
                                  ![g].retained = ~ok, ![g].cleanupError = ~ok]
  /\ UNCHANGED <<draining, lateAdmission>>

Offer(g, recipient) ==
  /\ (entries[g].phase = "failed" \/ (Bug = "offerBeforeReturn" /\ entries[g].phase = "closing"))
  /\ entries[g].offered = 0
  /\ entries' = [entries EXCEPT ![g].offered = recipient,
                                  ![g].retained = (Bug # "releaseOnOffer")]
  /\ UNCHANGED <<draining, lateAdmission>>

Accept(g, recipient) ==
  /\ AllowRecipient /\ entries[g].phase = "failed" /\ entries[g].offered # 0
  /\ recipient = entries[g].offered \/ Bug = "wrongReceiver"
  /\ entries' = [entries EXCEPT ![g].phase = "transferred", ![g].retained = FALSE,
                ![g].accepted = recipient, ![g].receiptGen = g,
                ![g].receiptPrimary = entries[g].primary /\ Bug # "losePrimary",
                ![g].receiptError = entries[g].cleanupError, ![g].issues = 1]
  /\ UNCHANGED <<draining, lateAdmission>>

RepeatAccept(g, recipient) ==
  /\ entries[g].phase = "transferred" /\ recipient = entries[g].accepted
  /\ entries' = [entries EXCEPT ![g].issues = IF Bug = "duplicateReceipt" THEN 2 ELSE @]
  /\ UNCHANGED <<draining, lateAdmission>>

Drain == /\ ~draining /\ draining' = TRUE /\ UNCHANGED <<entries, lateAdmission>>

Next == Drain \/ \E g \in G :
             Reserve(g) \/ Claim(g) \/ (\E b \in BOOLEAN : Build(g,b) \/ Detach(g,b) \/ ReturnClose(g,b))
             \/ (\E reply \in {"success", "cancelled"} : Business(g,reply))
             \/ (\E r \in Receivers : Offer(g,r) \/ Accept(g,r) \/ RepeatAccept(g,r))

Spec == Init /\ [][Next]_vars
ProgressSpec == Spec /\ \A g \in G :
                 WF_vars(Claim(g)) /\ WF_vars(\E b \in BOOLEAN : ReturnClose(g,b))
                 /\ WF_vars(\E r \in Receivers : Offer(g,r))
                 /\ WF_vars(\E r \in Receivers : Accept(g,r))

TypeOK == /\ draining \in BOOLEAN /\ lateAdmission \in BOOLEAN
          /\ entries \in [G -> [phase: Phases, retained: BOOLEAN, claims: 0..2,
               request: {"none","success","cancelled"}, calls: 0..3, primary: BOOLEAN,
               cleanupError: BOOLEAN, offered: 0..2, accepted: 0..2, receiptGen: 0..Generations,
               receiptPrimary: BOOLEAN, receiptError: BOOLEAN, issues: 0..2]]
BoundedCapacity == Cardinality(Held) <= Capacity
AdmissionClosed == ~lateAdmission
SingleClose == \A g \in G : entries[g].claims <= 1
NoBusinessReplay == \A g \in G : entries[g].calls = (IF entries[g].request = "none" THEN 0 ELSE 1)
PreserveCustody == \A g \in G : entries[g].retained = (entries[g].phase \in Live)
OfferAfterFailure == \A g \in G : entries[g].offered # 0 => entries[g].cleanupError
ExactReceipt == \A g \in G :
  entries[g].phase = "transferred" => /\ entries[g].accepted = entries[g].offered
    /\ entries[g].accepted \in Receivers /\ entries[g].receiptGen = g
    /\ entries[g].issues = 1 /\ entries[g].receiptError /\ entries[g].receiptPrimary = entries[g].primary
Safety == TypeOK /\ BoundedCapacity /\ AdmissionClosed /\ SingleClose
          /\ NoBusinessReplay /\ PreserveCustody /\ OfferAfterFailure /\ ExactReceipt
EventuallyResolved == \A g \in G :
  (entries[g].phase = "queued") ~> (entries[g].phase \in {"closed", "transferred"})
NeverOffered == ~\E g \in G : entries[g].offered # 0 /\ entries[g].retained
NeverOverlapping == Cardinality(Held) < 2
NeverTransferred == ~\E g \in G : entries[g].phase = "transferred" /\ entries[g].receiptPrimary
=============================================================================
