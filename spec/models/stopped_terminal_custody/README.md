# Custody of a terminal result after its Runtime stops

An external manager can give a conclusive terminal disposition to one specific in-process recipient. The original stopped owner keeps the obligation until it can prove a supported result and the same recipient holds that result. Historical observations and unrelated Runtime obligations keep their own lifetimes.

For example, a standalone Agent commits its final state and its original save acknowledgement is lost. After its dispatcher and physical workers stop, its recipient obtains the conclusive terminal observation from the original Store. The source records the recipient and result before releasing its registration. A later call on the same recipient can recover a lost management reply.

| Domain and observed evidence | Eligible disposition |
| --- | --- |
| Standalone Agent, exact actual terminal post-state | Confirm the terminal observation. A pre-state alone keeps the Agent's obligation. |
| Workflow, exact post-state with acknowledged retirement or exact stopped-session custody | Confirm its terminal snapshot. |
| Workflow, exact retirement or stopped-session custody plus authoritative pre-state under the backend's settlement guarantee | Confirm the original save failed, including absence when a new snapshot had been expected. No terminal snapshot is fabricated. |
| Missing, stale, unreadable or mixed proof, active worker or unsupported continuation | Keep custody. Other Runtime blockers independently prevent global cleanup. |

The [original source](stopped-source.svg) and [designated recipient](recipient.svg) have separate UML state machines. The recipient's acceptance and source removal are ordered inside the protected transfer. A lost reply occurs after this internal transfer and cannot revoke the fact of acceptance.

A late Workflow save can miss its ordinary retirement acknowledgement. Dispatcher teardown can independently retain the exact started session, original receiver, terminal operation and owner token. In this case the source may release only that session after the proved disposition is accepted; another session or a missing association keeps the obligation. The two pieces of evidence have distinct meanings in the model. During original dispatcher teardown, a previously adopted exact retirement whose acknowledgement was lost may receive a fresh acknowledgement before the original transport waiter is settled. The same retirement, receiver and operation must match. A never-adopted or different retirement cannot be acknowledged on its behalf. This limited teardown step precedes manager-side transfer and gives the manager no authority to run a business callback.

The finite model represents the two domains, one original operation and receipt, two recipient names, one possible lost reply, two physical barriers and one unrelated blocker. Exact registration, domain adoption, saved revision and same-subject proof are abstract inputs. The implementation must establish them independently. The offer, recipient acceptance, source confirmation and release split the linearized transfer into proof steps. These internal steps do not imply an application callback or a process-crash protocol. A competing confirmation naming B is deliberately rejected by ExactCustody. Reconciliation may finish global cleanup only when all other requirements hold. An unchanged original shutdown result is independent of that later management outcome.

An independent explicit application reset can clear this original default Runtime only after management has already recorded successful finalization. Reading the historical response does not initiate cleanup or replacement. A concurrent explicit reset may install a new generation before this caller finishes; checking the original instance under the default lock prevents clearing that successor. The model starts from an originally incomplete shutdown and only covers deferred finalization; the normal originally clean shutdown is covered by existing Ruby tests.

The 37 settings check conditional progress under fair management, ownership and physical safety, impossible early release rules and reachable positive evidence. In the missing-recipient and unrelated-blocker cases the stronger progress claims intentionally fail. No case claims stopped Agent pre-state or pending Workflow continuation recovery. Backend settlement, transaction ordering and immutable receipt materialization require separate tests.

```sh
python3 spec/models/check_configurations.py spec/models/stopped_terminal_custody \
  --jar /path/to/tla2tools-1.7.4.jar --output /tmp/stopped-terminal-custody
```

Each configuration has its own .cfg and declared expected result in cases.json. A deliberate invariant mutation must yield its named violation. Syntax errors and unexpected temporal counterexamples fail validation.

A stopped standalone Agent can explicitly retry an exact captured pre-state. The model makes the captured retry commit a separate action after all workers are quiet. The same post-state check and acknowledgement must then succeed before release. The additional configurations exercise progress, foreign custody refusal and a mutation which permits a write without exact authority.
