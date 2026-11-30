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

      def initialize(subject, root:, current:, store:, participant:, prepare_outcome:, on_preparation:, on_partial:)
        @subject, @root, @current, @store = subject, root, current, store
        @participant, @prepare_outcome, @on_preparation = participant, prepare_outcome, on_preparation
        @on_partial = on_partial
        @decision_started = false
      end

      def materialize(persistence:)
        unless persistence.equal?(@store)
          raise Phronomy::Persistence::StateConflictError, "Agent outcome planning belongs to another Store"
        end
        @store.coordinator.atomic { |scope| materialize_in(scope) }
      end

      def materialize_in(scope)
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
          facts = @participant.__send__(:read_change_facts, subject, scope)
          # A fresh transaction may discard incomplete reads. Once selection
          # starts, even an exception or a nonlocal exit cannot reopen it.
          @decision_started = true
          state, pending, state_data, participation = @participant.__send__(:terminal_outcome_plan, subject, scope, facts, retentions)
          if state && (!subject.extension || state.binding_key != subject.extension.binding_key || state.binding_version != subject.extension.binding_version)
            raise Phronomy::ConfigurationError, "Execution extension identity cannot change"
          end
          if pending && !(subject.cancel_requested || subject.recovery_required)
            raise ArgumentError, "pending work requires cancellation or recovery"
          end
          build_preparation(records, before, state, pending, state_data, participation, subject.cancel_requested)
        end
      rescue Exception => error # rubocop:disable Lint/RescueException
        @decision_error ||= error if @decision_started
        raise
      end

      private

      def build_preparation(records, before, state, pending, state_data, participation, cancelled)
        plan = @prepare_outcome.call(records, state, pending, cancelled)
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
