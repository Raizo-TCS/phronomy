# frozen_string_literal: true

module Phronomy
  module Agent
    # Process-local execution connection selected by composition. Agent owns
    # admission, progress, approval, durable outcome and recovery decisions;
    # this extension supplies serial delivery, session routing and resources.
    # Environments and session handles are never persistence authority.
    # @api private
    class ExecutionEnvironment
      class << self
        def install_provider(provider)
          raise ArgumentError, "Agent execution provider must be callable" unless provider.respond_to?(:call)
          previous = @provider
          @provider = provider
          previous
        end

        def current
          @provider&.call(create: true) || unconfigured!
        end

        # A configured provider may have no live environment to inspect.
        def existing
          (@provider || unconfigured!).call(create: false)
        end

        private

        def unconfigured!
          raise Phronomy::ConfigurationError, "Agent execution environment has not been configured"
        end
      end

      # Coordinated history removal must exclude both new admissions and
      # accepted work, including when all identified Agents have been unloaded.
      # The caller supplies the exact executions and validates durable authority
      # in a separate transaction while these identity reservations remain held.
      # @api private
      def with_idle_history_owners(persistence:, executions:, anchor: nil)
        if Phronomy::WaitPolicy.blocking_forbidden?
          raise Phronomy::EventLoopReentrancyError, "History release requires a host thread"
        end
        assert_custody_query_available!
        ownership.with_idle_owners(anchor, executions.keys) do |owners|
          target = existing_receiver
          owners.each do |id, owner|
            if owner && !owner.persistence.equal?(persistence)
              raise Phronomy::Persistence::StateConflictError, "History Agent belongs to another Store"
            end
            next unless target
            if target.registry.agent_execution_admitted?(id) || executions.fetch(id).any? { |execution_id|
              target.observe_execution_custody(agent_id: id, execution_id: execution_id, environment: self).wait_result
            }
              raise Phronomy::AgentBusyError, "Agent #{id.inspect} retains local execution custody"
            end
          end
          assert_custody_query_available!
          yield
        end
      end

      # Route through the original invocation. Sessionless work has its own owner.
      def publish_save(command, error, &publish)
        state = registry.agent_execution_state(command.execution_id) if command.state_required
        boundary = state&.invocation&.save_boundary
        return publish.call unless boundary&.waiting_for?(command.fsm_session_id)
        return if boundary.deliver(error, &publish)
        boundary.delivery_refused(Phronomy::ExecutionRehydrationRequiredError.new(
          "Terminal result delivery rejected for #{command.execution_id}"
        ))
      end

      def receiver = raise(NotImplementedError)
      def existing_receiver = raise(NotImplementedError)
      def registry = receiver.registry
      def existing_registry = existing_receiver&.registry
      def ownership = raise(NotImplementedError)
      def existing_ownership = raise(NotImplementedError)
      def assert_custody_query_available! = raise(NotImplementedError)
      def executing? = raise(NotImplementedError)
      def session_phase(id) = raise(NotImplementedError)
      def submit(**options, &operation) = raise(NotImplementedError)
      def submit_authorization(timeout:, cancellation_token:, &operation) = raise(NotImplementedError)
      def build_llm_client(adapter:) = raise(NotImplementedError)
      def build_agent_session(invocation:, persist_outcome: false, resume_event: nil, resume_phase: nil) = raise(NotImplementedError)
      def build_tool_session(invocation:, parent_sink:, resume_event: nil, resume_phase: nil) = raise(NotImplementedError)
      def register_observed_session(session, name:, &on_complete) = raise(NotImplementedError)
      def register_session(session, completion:) = raise(NotImplementedError)
      def retire_session(fsm_session_id:, error:) = raise(NotImplementedError)
    end
  end
end
