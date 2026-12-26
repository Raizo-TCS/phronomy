# frozen_string_literal: true

# Preserve the previous private marker for existing integrations.
Phronomy::Concurrency::WorkerInputRestricted = Phronomy::ManagedObject

Phronomy::Execution.backend_provider = lambda {
  Phronomy::RuntimeExecutionBackend.new(runtime: Phronomy::Runtime.instance)
}

# Select once per parent, before installing controls. Session creation and
# pool acquisition remain lazy, even if a request is already cancelled.
Phronomy::InvocationRunner.provider = lambda {
  runtime = Phronomy::Runtime.instance
  # An admitted parent can start during shutdown grace, after the ordinary
  # submission backend has stopped accepting new timer requests.
  after = ->(seconds, &callback) { runtime.__timer_queue.after(seconds, &callback) }
  backend = Phronomy::RuntimeExecutionBackend.new(runtime: runtime)
  Phronomy::InvocationRunner.new(backend: backend, after: after) do |**definition|
    Phronomy::FSMSession.new(**definition, event_loop: runtime.event_loop)
  end
}

# Resolve the logger at delivery time so scoped configuration changes apply.
notification_labels = {
  on_complete: "[AsyncResult] on_complete",
  on_cancel: "[CancellationToken] on_cancel",
  on_physical_complete: "[PhysicalCompletionTask]"
}.freeze

Phronomy::ExecutionNotifications.install_reporter do |kind, error|
  Phronomy::RuntimeSettings.current.logger&.error do
    "#{notification_labels.fetch(kind)} callback raised #{error.class}: #{error.message}"
  end
end

Phronomy::Tracing::Automatic.finish_submission = lambda { |&operation|
  runtime = Phronomy::Runtime.instance
  submitter = Phronomy::RuntimeExecutionBackend.new(runtime: runtime,
    pool_provider: -> { runtime.pool(:automatic_tracing, size: 1, queue_size: 100) })
  Phronomy::Execution.submit(submitter: submitter, admission: :immediate, &operation)
}

# Bind cleanup before discovery. Keep SDK code lazy and pin submission and
# shutdown custody to the same Runtime even after the default changes.
Phronomy::Tools::McpTransportRegistry.provider = lambda {
  runtime = Phronomy::Runtime.instance
  key = Phronomy::Tools::McpTransportRegistry
  runtime.__shutdown_participant(key: key) || begin
    submitter = Phronomy::RuntimeExecutionBackend.new(runtime: runtime,
      pool_provider: -> { runtime.pool(:mcp_cleanup, size: 2, queue_size: 100) })
    participant = key.new { |&operation|
      Phronomy::Execution.submit(submitter: submitter, admission: :immediate, &operation)
    }
    runtime.__register_shutdown_participant(key: key, participant: participant)
  end
}
Phronomy::Tools::McpTransportRegistry.lookup = lambda { |runtime|
  (runtime || Phronomy::Runtime.__default_if_initialized)&.__shutdown_participant(
    key: Phronomy::Tools::McpTransportRegistry
  )
}
