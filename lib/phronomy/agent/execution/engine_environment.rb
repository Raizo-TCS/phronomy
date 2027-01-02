# frozen_string_literal: true

module Phronomy
  module Agent
    # Owns Agent delivery, session construction and local execution custody.
    # Construction alone starts no Runtime resources and creates no registry.
    # @api private
    class EngineEnvironment
      include Phronomy::EventLoopSessions

      def self.current = new

      def self.existing
        runtime = Phronomy::Runtime.__default_if_initialized
        new(runtime: runtime) if runtime
      end

      def initialize(runtime: Phronomy::Runtime.instance, receivers: Phronomy::EventLoopReceiver::Registry.new(runtime: runtime))
        @receivers = receivers
        @runtime = runtime
        @phase_reader = ->(session) { session.current_state }
        @submitter = Phronomy::RuntimeExecutionBackend.new(runtime: runtime)
      end

      def receiver = @receivers.fetch_or_register(EngineReceiver)
      def existing_receiver = @receivers.find(EngineReceiver)

      def ownership
        existing_ownership || @runtime.__register_shutdown_participant(
          key: OwnershipRegistry, participant: OwnershipRegistry.new(environment: self)
        )
      end

      def existing_ownership = @runtime.__shutdown_participant(key: OwnershipRegistry)

      # This diagnostic must not initialize or replace the originating Runtime.
      # @api private
      def assert_custody_query_available!
        unless @runtime.equal?(Phronomy::Runtime.__default_if_initialized) && @runtime.state == :running
          raise Phronomy::RuntimeShutdownError, "Agent custody observation requires its current running Runtime"
        end
        true
      end

      def executing? = @runtime.event_loop.current?
      def session_phase(id) = @runtime.event_loop.__read_session(id, reader: @phase_reader)
      def session_admitted?(id) = @runtime.event_loop.admitted_session?(id)
      def supports_submission_rejection? = true

      # Tool::Operation's public submitter protocol still uses on_full.
      def submit(on_full: nil, **options, &operation)
        options[:admission] = Phronomy::RuntimeExecutionBackend::ON_FULL.key(on_full) || :wait if on_full
        @submitter.submit(**options, &operation)
      end

      # Pool sizing is an execution resource choice, separate from Agent's
      # authorization decision and timeout selection. Read at submission time.
      def submit_authorization(timeout:, cancellation_token:, &operation)
        pool = @runtime.pool(:authorization,
          size: Phronomy::RuntimeSettings.current.authorization_pool_size,
          queue_size: Phronomy::RuntimeSettings.current.authorization_queue_size)
        pool.submit(timeout: timeout, cancellation_token: cancellation_token,
          on_full: :raise, &operation)
      end

      def build_llm_client(adapter:)
        Phronomy::LLMAdapter::AsyncClient.new(adapter: adapter, submitter: self)
      end

      def build_agent_session(invocation:, persist_outcome: false, resume_event: nil, resume_phase: nil)
        EngineSessionBuilder.build(invocation: invocation, environment: self, persist_outcome: persist_outcome,
          event_loop: @runtime.event_loop, resume_event: resume_event, resume_phase: resume_phase)
      end

      def build_tool_session(invocation:, parent_sink:, resume_event: nil, resume_phase: nil)
        ToolSessionBuilder.build(invocation: invocation, environment: self,
          event_loop: @runtime.event_loop, parent_event_sink: parent_sink,
          resume_event: resume_event, resume_phase: resume_phase)
      end

      def register_session(session, completion:)
        reader = @phase_reader if session.context.is_a?(AgentInvocation)
        if reader && (boundary = session.context.save_boundary)
          return session.register(completion: completion, receiver: receiver, reader: reader,
            retirement_handlers: {adopt: boundary.method(:receive_retirement),
                                  acknowledge: boundary.method(:acknowledge)})
        end
        session.register(completion: completion, reader: reader)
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

      def registry = receiver.registry
      def existing_registry = existing_receiver&.registry
    end
  end
end
