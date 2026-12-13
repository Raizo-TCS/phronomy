# frozen_string_literal: true

Phronomy::Execution.backend_provider = lambda {
  Phronomy::ExecutionBinding.new(runtime: Phronomy::Runtime.instance)
}

Phronomy::Tracing::Automatic.finish_submission = lambda { |&operation|
  runtime = Phronomy::Runtime.instance
  submitter = Phronomy::ExecutionBinding.new(runtime: runtime,
    pool_provider: -> { runtime.pool(:automatic_tracing, size: 1, queue_size: 100) })
  Phronomy::Execution.submit(submitter: submitter, admission: :immediate, &operation)
}

receiver_binding = nil
Phronomy::ExecutionReceiver.install_binding(lambda {
  receiver_binding ||= Phronomy::ExecutionReceiverBinding::Registry.new(
    stopped_receivers: [Phronomy::Agent::ExecutionRegistry, Phronomy::WorkflowExecutionRegistry]
  )
})

# Bind cleanup before discovery. Keep SDK code lazy and pin submission and
# shutdown custody to the same Runtime even after the default changes.
Phronomy::Tools::McpTransportRegistry.provider = lambda {
  runtime = Phronomy::Runtime.instance
  key = Phronomy::Tools::McpTransportRegistry
  runtime.__shutdown_participant(key: key) || begin
    submitter = Phronomy::ExecutionBinding.new(runtime: runtime,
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
