# frozen_string_literal: true

module Phronomy
  module Agent
    # Retains a validated native terminal subject across guarded storage reads.
    # The retained operation serializes all access on its existing worker lane.
    # @api private
    class OutcomePlanning
      Subject = Data.define(:agent_id, :execution_id, :extension, :cancel_requested, :recovery_required, :finishing) do
        def kind = :terminal
        def operations = []
        def finishing? = finishing
      end

      def initialize(subject, root:, current:, store:, participant:, prepare_outcome:, on_preparation:, on_partial:, read_facts:, select_plan:, approval_selection: nil)
        @subject, @root, @current, @store = subject, root, current, store
        @participant, @prepare_outcome, @on_preparation = participant, prepare_outcome, on_preparation
        @read_facts, @select_plan = read_facts, select_plan
        @on_partial, @approval_selection = on_partial, approval_selection
        @decision_started = false
      end

      def reconcile(persistence:)
        require_store!(persistence)
        @store.coordinator.atomic do |scope|
          with_guarded_source(scope, recovering: true) do
            # A read fault precedes all writes. Positive source observations
            # prove this attempt did not commit; they grant no right to encode.
            Phronomy::Persistence::SaveOutcome.new(disposition: :not_committed, original_error: nil, read_error: nil)
          end
        end
      end

      def materialize(persistence:)
        require_store!(persistence)
        @store.coordinator.atomic { |scope| materialize_in(scope, recovering: true) }
      end

      def materialize_in(scope, recovering: false)
        with_guarded_source(scope, recovering: recovering) do |records, before, subject, facts|
          # A fresh transaction may discard incomplete reads. Once selection
          # starts, even an exception or a nonlocal exit cannot reopen it.
          @decision_started = true
          prepare_outcome = @prepare_outcome
          select_approval = if @approval_selection
            lambda do |observed|
              subject, prepare_outcome = @approval_selection.call(observed)
              subject
            end
          end
          state, pending, state_data, participation = @select_plan.call(subject, scope, facts, before.fetch(1), &select_approval)
          if state && (!subject.extension || state.binding_key != subject.extension.binding_key || state.binding_version != subject.extension.binding_version)
            raise Phronomy::ConfigurationError, "Execution extension identity cannot change"
          end
          if pending && !(subject.cancel_requested || subject.recovery_required)
            raise ArgumentError, "pending work requires cancellation or recovery"
          end
          build_preparation(records, before, state, pending, state_data, participation, subject.cancel_requested, prepare_outcome: prepare_outcome)
        end
      rescue Exception => error # rubocop:disable Lint/RescueException
        @decision_error ||= error if @decision_started
        raise
      end

      private

      def require_store!(persistence)
        return if persistence.equal?(@store)
        raise Phronomy::Persistence::StateConflictError, "Agent outcome planning belongs to another Store"
      end

      def with_guarded_source(scope, recovering:)
        raise @decision_error if @decision_error
        raise Phronomy::Error, "Agent outcome selection cannot be repeated" if @decision_started
        unless scope.outermost?
          raise Phronomy::Persistence::TransactionError, "Agent outcome planning requires its own outer transaction"
        end
        @participant.guard_change(@subject, scope)
        @store.guard_agents(scope, agent_ids: [@subject.agent_id])
        agent_state = ExecutionChange.read_agent_evidence(store: @store, agent_id: @subject.agent_id,
          execution_id: @subject.execution_id, journal_position: @root.journal_position, scope: scope)
        retentions = Phronomy::Values::Immutable.json(@participant.change_evidence(@subject, scope))
        before = [Phronomy::Values::Immutable.copy(agent_state), retentions].freeze
        subject = @subject.with(cancel_requested: @subject.cancel_requested || agent_state.fetch(4))
        @store.participate(scope) do |records|
          records.assert_agent_watermark!(agent_id: subject.agent_id, agent_revision: @root.agent_revision, journal_position: @root.journal_position)
          execution = agent_state.fetch(1)
          unless execution.fetch("agent_id") == subject.agent_id && execution.fetch("execution_revision") == @current.execution_revision &&
              execution.dig("metadata", "execution_extension") == @current.metadata["execution_extension"]
            raise Phronomy::Persistence::StateConflictError, "Execution changed before outcome preparation"
          end
          yield records, before, subject, @read_facts.call(subject, scope, retentions, recovering: recovering)
        end
      end

      def build_preparation(records, before, state, pending, state_data, participation, cancelled, prepare_outcome:)
        plan = prepare_outcome.call(records, state, pending, cancelled)
        after = plan.after(before: before, state_data: state_data, participation: participation)
        values = {before: before, after: after, result: plan.outcome}.freeze
        @on_preparation.call(values, plan).materialize(persistence: @store)
      rescue OutcomeTextProjection::Required => error
        @on_partial&.call(error.projection.bind(before: before, state_data: state_data,
          participation: participation, persistence: @store, participant: @participant))
        raise error.cause
      end
    end
  end
end
