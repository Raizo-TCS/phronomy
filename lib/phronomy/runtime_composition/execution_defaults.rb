# frozen_string_literal: true

Phronomy::Execution.backend_provider = -> { Phronomy::ExecutionBinding }

Phronomy::ExecutionReceiver.install_binding(-> { Phronomy::ExecutionReceiverBinding })

# Bind cleanup before discovery. Keep SDK code lazy and pin submission and
# shutdown custody to the same Runtime even after the default changes.
Phronomy::Tools::McpTransportRegistry.provider = lambda {
  runtime = Phronomy::Runtime.instance
  key = Phronomy::Tools::McpTransportRegistry
  runtime.__shutdown_participant(key: key) || runtime.__register_shutdown_participant(
    key: key, participant: key.new { |&operation|
      Phronomy::Execution.submit(runtime: runtime, pool_name: :mcp_cleanup,
        size: 2, queue_size: 100, on_full: :raise, &operation)
    }
  )
}
Phronomy::Tools::McpTransportRegistry.lookup = lambda { |runtime|
  (runtime || Phronomy::Runtime.__default_if_initialized)&.__shutdown_participant(
    key: Phronomy::Tools::McpTransportRegistry
  )
}
