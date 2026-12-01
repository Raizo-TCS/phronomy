--------------------- MODULE SubagentHistoryRemoval ---------------------
EXTENDS Naturals
CONSTANTS Mode, Bug
VARIABLES caller, history, saved, current, terminal, imported, matching, acknowledged, quiet
vars == <<caller, history, saved, current, terminal, imported, matching, acknowledged, quiet>>
Init == /\ caller = "idle" /\ history = "held" /\ saved = 0 /\ current = 0
        /\ terminal \in BOOLEAN /\ imported \in BOOLEAN
        /\ quiet \in BOOLEAN /\ acknowledged \in BOOLEAN /\ matching \in BOOLEAN
Begin == /\ caller = "idle" /\ caller' = "read" /\ saved' = current
         /\ UNCHANGED <<history,current,terminal,imported,matching,acknowledged,quiet>>
Replace == /\ caller = "read" /\ current = 0 /\ current' = 1
           /\ UNCHANGED <<caller,history,saved,terminal,imported,matching,acknowledged,quiet>>
Settle == /\ caller = "read" /\ ~quiet /\ quiet' = TRUE
          /\ UNCHANGED <<caller,history,saved,current,terminal,imported,matching,acknowledged>>
Eligible == /\ (quiet \/ Bug = "physical") /\ terminal /\ (saved = current \/ Bug = "stale")
            /\ (Mode = "explicit" \/
                  ((imported \/ (acknowledged /\ Bug = "ack"))
                    /\ (matching \/ Bug = "identity")))
Decide == /\ caller = "read"
          /\ caller' = IF Eligible THEN "success" ELSE "refused"
          /\ history' = IF Eligible THEN "removed" ELSE history
          /\ UNCHANGED <<saved,current,terminal,imported,matching,acknowledged,quiet>>
Next == Begin \/ Replace \/ Settle \/ Decide
Spec == Init /\ [][Next]_vars /\ WF_vars(Begin) /\ WF_vars(Decide)
SafeRemoval == history = "removed" =>
                (quiet /\ terminal /\ current = saved /\ (Mode = "explicit" \/ (imported /\ matching)))
RefusalHolds == caller = "refused" => history = "held"
Answer == <>(caller \in {"success", "refused"})
Witness == caller # "success"
=============================================================================
