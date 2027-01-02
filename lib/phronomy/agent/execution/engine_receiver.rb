# frozen_string_literal: true

module Phronomy
  module Agent
    # Connects Agent commands and physical completion to one serial owner.
    # @api private
    class EngineReceiver < Phronomy::EventLoopReceiver
      attr_reader :registry

      PhysicalCompletion = Data.define(:execution_id, :token)
      CustodyQuery = Data.define(:agent_id, :execution_id, :environment, :completion)
      private_constant :PhysicalCompletion, :CustodyQuery

      def initialize(channel:)
        super
        @registry = ExecutionRegistry.new(synchronize: method(:synchronize),
          admit: method(:admit), assert_owner: method(:assert_serial_owner!))
      end

      def idle? = registry.idle_locked?
      def stopped_cleanup_ready_locked? = registry.stopped_cleanup_ready_locked?
      def stopped_workers_quiescent? = @channel.stopped_workers_quiescent?
      def transfer_stopped_terminal(operation, &block) = registry.transfer_stopped_terminal(operation, &block)

      def deliver(command)
        assert_serial_owner!
        case command
        when PhysicalCompletion
          deferred = registry.complete_agent_physical_work(command.execution_id, command.token)
          deferred&.coordinator&.deliver_on_event_loop(deferred)
        when CustodyQuery
          deliver_custody_query(command)
        when OutcomeRecoveryOperation::Observe, OutcomeRecoveryOperation::Ready,
            ApprovalRecoveryOperation::Observe, ApprovalRecoveryOperation::Ready,
            DispatchRecoveryOperation::Observe, DispatchRecoveryOperation::Ready,
            InitialPreparationRecoveryOperation::Observe, InitialPreparationRecoveryOperation::Ready
          command.operation.deliver(command)
        else
          command.coordinator.deliver_on_event_loop(command)
        end
      end

      # Queue behind ordinary delivery so settling a waiter before owner release
      # does not expose the intermediate state to a coordinating host caller.
      # @api private
      def observe_execution_custody(agent_id:, execution_id:, environment:)
        completion = Phronomy::AsyncResult.deferred(name: "agent-custody:#{execution_id}")
        query = CustodyQuery.new(agent_id: agent_id.to_s.dup.freeze,
          execution_id: execution_id.to_s.dup.freeze, environment: environment, completion: completion)
        unless post(query, completion: completion)
          completion.fail(Phronomy::RuntimeShutdownError.new("Agent custody observation was rejected"))
        end
        completion
      rescue => error
        completion&.fail(error)
        completion || raise
      end

      private def deliver_custody_query(query)
        query.environment.assert_custody_query_available!
        pending = registry.custody_pending?(query.agent_id, query.execution_id)
        query.completion.complete(pending)
      rescue => error
        query.completion.fail(error)
      end

      def shutdown(error:)
        ExecutionShutdown.call(registry, error)
      end

      # Registers one execution-owned asynchronous operation for physical
      # quiescence supervision. OffloadPool tasks expose a private physical
      # completion signal; custom asynchronous handles are required to make their
      # ordinary completion mean that no residual execution-affecting work remains.
      # @api private
      def supervise_agent_operation(execution_id, operation)
        assert_serial_owner!
        key = execution_id.to_s
        unless operation.respond_to?(:on_complete)
          raise ArgumentError, "supervised operation must expose on_complete"
        end

        physically_done = if operation.respond_to?(:physical_complete?)
          operation.physical_complete?
        elsif operation.respond_to?(:done?)
          operation.done?
        else
          false
        end
        return operation if physically_done

        token = registry.track_agent_physical_work(key)

        callback = lambda do
          accepted = post(PhysicalCompletion.new(execution_id: key, token: token))
          unless accepted
            Phronomy::RuntimeSettings.current.logger&.warn(
              "[Phronomy] EventLoop rejected physical-completion delivery for #{key}"
            )
          end
        end

        if operation.respond_to?(:on_physical_complete)
          operation.on_physical_complete(&callback)
        else
          operation.on_complete { |_value, _error| callback.call }
        end
        operation
      end
    end
  end
end
