# Removing native subagent history

The store can remove a coordination record when the application requests its explicit removal, or the application can require prior business import. An acknowledgement of a terminal result permits specific paired unloads and carries no authority to assert that business import occurred.

For example, after a failed child action a terminal parent may acknowledge its exact result. Requiring import then preserves the child history and its holds. Explicit historical removal is still available under its documented conditions.

The model abstracts one existing child and two revisions of the parent extension. The two identifiers represent the extension state reference read initially and the reference current under the sorted Agent guards. The terminal flag abstracts the original parent and child terminal checks. Every counterexample is expected for its deliberately changed rule. Fair scheduling of Begin and Decide models a live store operation. Ruby tests cover real imported and acknowledged results; the model assumes faithful reservation checks and transactional serialization. Missing children after cancellation, multiple children, physical Handoff owners and transport cleanup are outside this model.

Run TLC on SubagentHistoryRemoval.tla with each supplied configuration. The import and explicit configurations must satisfy SafeRemoval, RefusalHolds and Answer. The ack, stale and identity mutations must violate SafeRemoval. The reachable configuration must violate Witness, demonstrating a successful guarded removal.
