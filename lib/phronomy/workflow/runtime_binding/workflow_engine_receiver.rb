# frozen_string_literal: true

module Phronomy
  # Receives Workflow control messages and routes signals on the original loop.
  # @api private
  class WorkflowEngineReceiver < Phronomy::EventLoopReceiver
    attr_reader :registry

    StopTaskExecutions = Data.define(:error)
    private_constant :StopTaskExecutions

    def initialize(channel:)
      super
      @registry = WorkflowExecutionRegistry.new(synchronize: method(:synchronize),
        admit: method(:admit), assert_owner: method(:assert_serial_owner!))
    end

    def idle? = registry.idle_locked?
    def stopped_cleanup_ready_locked? = registry.stopped_cleanup_ready_locked?
    def shutdown_cleanup_ready? = registry.shutdown_cleanup_ready?
    def stopped_workers_quiescent? = @channel.stopped_workers_quiescent?

    def deliver(command)
      assert_serial_owner!
      case command
      when WorkflowTerminalOperation::Observe, WorkflowTerminalOperation::Ready
        command.operation.deliver(command)
      when WorkflowTaskReception::Notification
        registry.task_execution_for(command.reception)&.receive(command)
      when WorkflowTaskReception::DeliveryFailure
        registry.task_execution_for(command.reception)&.delivery_failed(command.reception, command.error)
      when WorkflowTaskReception::Cancellation
        registry.task_execution_for(command.reception)&.receive_cancellation(command.reception)
      when StopTaskExecutions
        registry.task_executions.each { |execution| execution.stop(command.error) }
      else
        command.runner.deliver_on_event_loop(command)
      end
    end

    def post_to_workflow(workflow_instance_id:, event:, payload: nil)
      route_event(type: event.to_sym, payload: payload) do
        registry.signal_target_locked(workflow_instance_id)
      end
    end

    def transfer_stopped_terminal(operation, &block)
      @channel.transfer_stopped_session(self, operation.fsm_session_id, operation) do |stopped_session|
        registry.transfer_stopped_terminal_locked(operation, stopped_session, &block)
      end
    end

    def shutdown(error:)
      WorkflowExecutionShutdown.call(registry, error)
    end

    # Called under Runtime's lifecycle lock. Only queue owner-side decisions;
    # do not call application code or acquire Runtime again from here.
    def begin_draining
      return unless registry.begin_draining

      post(StopTaskExecutions.new(error: Phronomy::RuntimeShutdownError.new("Runtime stopped Workflow task execution")))
    end

    def wait_until_idle(_deadline)
      # EventLoop's existing admission/delivery accounting owns the drain wait.
      true
    end

    def task_delivery_failed(reception, error)
      return unless reception.active? && registry.task_execution_for(reception)

      failure = WorkflowTaskReception::DeliveryFailure.new(reception: reception, error: error)
      return if post(failure)

      fail_task_observer(reception, error)
    rescue => delivery_error
      fail_task_observer(reception, error || delivery_error)
    end

    private

    def fail_task_observer(reception, error)
      # A fully unavailable owner cannot safely release admission or claim a
      # durable terminal result. Settle observation only; shutdown owns cleanup.
      registry.task_execution_for(reception)&.result_task&.fail(error) if reception.active?
    end
  end
end
