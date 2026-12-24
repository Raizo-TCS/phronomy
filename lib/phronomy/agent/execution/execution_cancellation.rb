# frozen_string_literal: true

module Phronomy
  module Agent
    # Wakes the existing execution cancellation token. Durable owners record the
    # request first; this notification is replaceable after Runtime loss.
    # @api private
    class ExecutionCancellation
      Command = Data.define(:coordinator, :execution_id, :agent_id)

      def self.signal(execution_id, agent_id, environment:)
        command = Command.new(coordinator: new(environment), execution_id: execution_id, agent_id: agent_id)
        environment.receiver.post(command)
      rescue Phronomy::RuntimeShutdownError
        false
      end

      def initialize(environment)
        @environment = environment
      end

      def deliver_on_event_loop(command)
        state = @environment.registry.agent_execution_state(command.execution_id)
        return unless state && state.agent.agent_id == command.agent_id
        state.invocation&.request_cancellation!
        state.coordinator.deliver_on_event_loop(command)
      rescue Phronomy::RuntimeShutdownError
        # The drain deadline can expire between accepting and handling this
        # notification. The next owner can still read the durable request.
        false
      end
    end
  end
end
