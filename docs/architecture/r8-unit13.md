# Workflow execution and Engine ownership

Workflow owns the meaning of a segment. Engine advances the segment on its
owning Runtime. The Workflow builder selects the execution environment once
and passes it to the runner. The compiler, session, receiver and terminal
policy live in `workflow/execution` alongside the runner.

## Compiling and running a Workflow

| Owner | Decision or guarantee |
| --- | --- |
| Workflow::Builder | Create one WorkflowEngineEnvironment for the compiled Workflow. |
| WorkflowRunner and WorkflowExecutionRegistry | Admit one owner, restore state, route signals and retain responsibility until the outcome is known. |
| WorkflowPhaseMachineBuilder | Compile the topology into state_machines and translate transition destinations. WorkflowActionRules defines the callback rules. |
| WorkflowEngineEnvironment | Capture the Runtime, register receivers on demand, and construct sessions and their terminal policies using that owner. |
| WorkflowEngineReceiver and WorkflowTaskSession | Route control messages to the registered execution and advance task states through Engine protocols. |
| Engine | Serialize delivery, advance the FSM and apply the terminal decision. |
| Execution | Define how callers observe completion, results and cancellation. |

Loading the library does not create a default Runtime. Compilation captures
the Runtime without starting an EventLoop, workers or an execution registry.
A lookup on an unused Workflow leaves it unused. Starts, durable loads, live
signals, terminal saves and admission release all use the same owner. Changing
the default affects future compilations. A stopped owner rejects new work.

The Workflow instance ID, admission token and FSM session ID are distinct.
The receiver resolves the current target and sends the event under the same
lifecycle lock. Application callbacks run in exit, transition, entry order.

## Completion and durable state

The DSL uses `:__finish__` for a transition destination. The compiler converts
it to the Engine's internal marker. The Workflow environment separately passes
`Workflow::Completion::FINISHED_PHASE` to each session. A normal finish,
including a state with no outgoing transition, supplies `:__end__` to the
context. A wait supplies the current state name.

FSMSession calls the context's optional `set_graph_metadata` hook before the
terminal policy starts. The hook works with application-defined contexts.
Engine forwards the supplied value without interpreting the Workflow's
snapshot format. Other session users retain the default Engine marker.

Setting a phase does not confirm persistence. WorkflowTerminalPersistence
classifies the outcome of a save, including readback after a lost reply.
WorkflowTerminalPolicy maps success, known failure and unknown outcome to
complete, fail and retire. Only a confirmed save permits durable success.
An uncertain outcome retains recovery ownership. Reconciliation does not
repeat the save.

## Boundary checks

The architecture gate records the Workflow-to-Engine edge. It checks each
Ruby operation and RBS reference against its owner. In particular, the
runner and the terminal persistence logic cannot select a new Runtime.
Engine cannot depend on Workflow, and Workflow uses Persistence for durable
operations. Ownership tests cover replacement and shutdown of the default
Runtime. Completion tests vary the Engine marker across a saved wait to
check the result, saved phase and rejection of a stale event.

The former provider registration and Ruby environment base class have been
removed. The private RBS interface describes the runner's requirements.
Application entry points and persisted fields retain their existing formats.
