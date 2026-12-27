# Execution dependency ownership

Use the highest existing operation that expresses the caller's responsibility.
A facade is useful when it owns real coordination, not just because it reduces
arrows. These cases distinguish shared contracts from executable machinery.

| Caller / operation | Dependency after this change | Decision |
|---|---|---|
| ToolBinding result filter | AsyncResult private completion mapping | Remove duplicate physical-completion handling; source completion alone must not finish the filtered result |
| Automatic tracing finish | Runtime composition | Submit to a dedicated destination and observe the result |
| Approval listener dispatch | Invocation.run_async | Generic default-pool work; log admission and later callback errors |
| Agent/Workflow synchronous entry guard | Runtime.in_event_loop_context? | Query context without creating Runtime |
| Invocation | Execution contracts | Provide a position starter, execution scope and controls to the registered runner |
| Prompt templates and output parsers | Local methods | Synchronous formatting and parsing require no execution services |
| Agent lifecycle/state, capability and journal input markers | Execution Contracts | Methodless classification; preserve direct include and validation |
| Tool and async-client RBS token/result references | Execution Contracts / Execution Services | Keep real public type use in the graph; do not invent a domain facade for a token |
| LLM, VectorStore, Embeddings and Storage AsyncClients | Contracts + AsyncResult + Runtime/pools | Intended bridge; keep specialized submission, token and admission rules |
| Agent ExecutionCoordinator / MultiAgent binding | Concurrency operation binding | Own cancellation/deadline scope across an operation; execution controls propagate to children |
| Agent and Workflow runners / execution registries | Runtime, FSM session and control delivery | Framework connection and single-writer ownership; retain these explicit dependencies |
| Engine worker pool | AsyncResult and execution errors | Produces shared results using the contracts defined by Execution |

## Deadline registration

`ExecutionControls` and `Concurrency::Subscriptions` need only the
`_ExecutionTimers` contract. They register a callback with `after` and keep
the removal callback it returns. Engine owns the timer queue and delivers
notifications. Runtime composition installs the default destination provider.

- `Execution.submit_blocking` selects one destination for both the operation
  and its deadline. A change to the default during registration cannot move
  the operation to another destination.
- A standalone subscription uses the supplied timer. Without one, it calls
  `ExecutionDestination.after` only when it needs to register a future deadline.
  An expired deadline triggers the callback immediately.

For example, if a subscription registers on Runtime A and the default changes
to Runtime B, closing the subscription still removes the timer from A.
`Execution.after` delegates to the same default provider. Subscriptions do
not call back into the submission API.

## Dependency checks

The full dependency graph still includes references through shared error classes,
markers and RBS. Moving their source owners changes the interpretation of the
old Engine fan-in; it does not remove their actual use. The architecture gate
enforces Contracts-to-Contracts/Common only and rejects domain/backend/client
dependencies from Services or Engine. Layout is independent of those rules.

See [ADR-063](../decisions/063-execution-contracts-and-services.md) for the source
layout, behavior change and compatibility boundary.
