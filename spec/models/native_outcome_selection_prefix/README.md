# Native outcome selection after an interrupted read

An admitted parent can recover the storage reads that precede its first native outcome decision. Its owner keeps the original subject and the original failed observation. The new transaction must load fresh facts for every reserved child before it selects the outcome.

For example, a parent has received its business result. The first child's observation succeeds and the second read fails. A later reconciler waits for the original worker to settle and checks the original guarded pre-state and current child holds without entering selection or conversion. An explicitly authorized retry then acquires fresh guards and loads both children before it can select and save the outcome.

| Model action | Concrete boundary |
| --- | --- |
| Initial retained prefix | The worker failed to obtain the original guard extension or a child observation before it entered the domain decision. |
| ConfirmPre | A fresh read-only reconciliation may return confirmed pre-state only while both parent and reserved child authority match. A revoked hold leaves this unstarted prefix unavailable. An already encoded plan has its own pre-state evidence. It cannot start the first decision or invoke the first conversion. |
| Settle and ReadGuards | The original recovery lane serializes physical access. OutcomePlanning checks its original Store, obtains the guards in a fresh outer transaction on explicit retry and checks the fixed root/execution revisions, extension and retention facts. |
| Choose and Encode | The first complete read set enables the first policy decision. Fresh authority for the same parent and reserved children is required before the first conversion. If that authority is revoked, the owner keeps custody without entering the conversion. Restored holds allow a new explicit retry. Once decision or encoding starts it cannot be repeated as a way to complete a failed read. |
| GuardedWrite | The existing captured-write operation requires explicit permission, an unchanged eligible pre-state and current child authority. |

The [selection owner](selection-owner.svg) is a UML state machine for one retained job. The [previous client view](../native_parent_outcome_recovery/client-observer.svg) shows fresh recovery observations. The events link them: a failed original wait exposes the capability, a later observation can confirm pre-state and an explicit retry can start the decision, and each caller sees its own result.

TLC explores one parent, two representative child identities, two transaction epochs and one possible revision or authority change. An incomplete first transaction may have read one child. Its observation is stale across guard acquisition even if the child's durable status has the same value. The extension and first-child fault configurations have the same abstraction after all incomplete observations are dropped. An unavailable read or an unchanged conflict can stutter. A later failed read and repeated physical retries collapse to this same retained state in the diagram. Once the model enters the guarded decision, no external revision can interleave inside that transaction.

Under weak fairness a settled original worker, an available new read-only observation and readable stable data allow a pre-state observation. First selection and encoding additionally require an explicitly authorized retry. The two permission flags distinguish authorizing first preparation from authorizing a later write of an already prepared plan; a successful same-call retry may perform both. Saving additionally requires current write authority. The 30 settings include positive safety and conditional progress, deliberate rule mutations, reachable-state witnesses and deliberately absent progress premises. The separate [plain-text model](../native_outcome_text_completion/README.md) covers one specific externally supplied projection. The opaque state here represents all other incomplete plans at this level of abstraction.

Run from the repository root with the published TLC 1.7.4 JAR. The runner verifies its SHA-256 and reports the model, case, configuration and execution-log hashes.

```sh
python3 spec/models/check_configurations.py spec/models/native_outcome_selection_prefix \
  --jar /path/to/tla2tools-1.7.4.jar --output /tmp/native-outcome-selection
```

Inspect cases.json for the expected outcome of each named .cfg. An expected counterexample must identify the designated invariant or missing temporal premise. The checks assume the Store's locking and read-consistency contract. They do not establish persistence of an in-process capability across restart.
