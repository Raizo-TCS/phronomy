# Moving from v0.39.0 to the new invocation API

The development branch removes the old entry points without aliases. Select
the new method by the work each block performs. Keep the existing Agent,
Workflow and stream methods for their own operations.

| v0.39.0 | Development branch |
| --- | --- |
| `Phronomy::Blocking.call_async { ... }` | `Phronomy::Invocation.run_async { ... }` |
| `Phronomy::Execution.run_async(items) { ... }` | `Phronomy::Invocation.compose_async(items) { ... }` for starters returning handles |
| `Phronomy::Execution.run(items) { ... }` | `Phronomy::Invocation.compose(items) { ... }` for starters returning handles |
| `execution.invocation_context` in a starter | `invocation.context` on the supplied invocation |
| `Phronomy::TaskResult::Outcome` | `Phronomy::Execution::Outcome` |
| `Phronomy::TaskResult` | `Phronomy::AsyncResult` |
| `include Phronomy::Runnable` | Remove the mixin and implement the methods the component supports |

Replace inherited `batch(inputs, config: config)` with
`inputs.map { |input| component.invoke(input, config: config) }` for sequential
execution that stops at the first exception. A batch with a concurrency limit
of one still records failures and continues. Replace inherited single-yield
`stream` by calling `invoke` and delivering the returned value to the listener.
Component-specific streaming methods continue to provide their own events.

For synchronous work without separate controls, remove the nested submission
and pass the work directly. This binds the worker to the batch scope.

```ruby
# Previously
reads = Phronomy::Execution.run_async(paths) do |path, execution|
  Phronomy::Blocking.call_async(invocation_context: execution.invocation_context) { File.read(path) }
end

# Now
reads = Phronomy::Invocation.run_async(paths) { |path| File.read(path) }
```

For existing asynchronous operations, compose their handles. The starter runs
on the EventLoop. Keep it short and pass its context to owned operations.

```ruby
answers = Phronomy::Invocation.compose_async(agents, max_concurrency: 2) do |agent, invocation|
  agent.invoke_async(question, invocation_context: invocation.context)
end
```

If each operation has its own timeout, use explicit composition so that both
deadlines apply. For independent operations, omit the shared context and
manage their cancellation and lifetime separately.

```ruby
reads = Phronomy::Invocation.compose_async(paths, timeout: 30) do |path, invocation|
  Phronomy::Invocation.run_async(timeout: 5, invocation_context: invocation.context) do
    File.read(path)
  end
end
```

A single operation returns its own value when awaited. Passing an array of one
item still produces an array of outcomes. Inspect each status before using its
value. For work that has already started, use `AsyncResult.all_settled`.

Never infer that work has started from an asynchronous method returning.
On whole-execution timeout, cancellation or incomplete delivery, inspect
`error.outcomes`. An unfinished position can have ongoing physical effects.
Reconcile those effects before considering a retry.

See the [composition guide](../async-composition.md) for ownership and timing.
