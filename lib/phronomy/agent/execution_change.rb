# frozen_string_literal: true

module Phronomy
  module Agent
    # Limited synchronous participant SPI. Agent owns all record mutations,
    # revision checks and outcome publication. A participant owns its own
    # transaction and passes only an opaque extension and a transfer receipt.
    # @api public
    class ExecutionChange
      attr_reader :kind, :agent_id, :execution_id, :extension, :operations,
        :control_request, :cancel_requested, :recovery_required, :durable_context,
        :correlation, :coordinator

      # Agent execution constructs changes; applications implement participants.
      # @api private
      def initialize(agent:, current:, root:, kind:, updated: nil, terminal: nil, config: {}, prepare_outcome: nil, on_preparation: nil, on_prepared: nil, &write)
        @agent, @store, @current, @root = agent, agent.persistence, current, root
        @coordinator = @store.coordinator
        @kind, @updated, @write = kind, updated, write
        @prepare_outcome, @on_preparation, @on_prepared = prepare_outcome, on_preparation, on_prepared
        @agent_id, @execution_id = current.agent_id, current.execution_id
        @extension = current.metadata["execution_extension"] && ExecutionExtensionState.from_h(current.metadata["execution_extension"])
        @correlation = Phronomy::Values::Immutable.copy(current.metadata["reservation"])
        @control_request = terminal&.handoff
        @cancel_requested = terminal&.cancel_requested || false
        error = terminal && (terminal.callback_failure&.to_stream_callback_error || terminal.source_error || terminal.block_error || terminal.invocation_error)
        @control_request = nil if error || terminal&.phase == :suspended
        @recovery_required = error.is_a?(Phronomy::ExecutionRehydrationRequiredError)
        @finishing = kind == :terminal && !@recovery_required && (error || terminal.phase != :suspended)
        @operations = Array(updated&.metadata&.fetch(ExecutionMetadata::TOOL_BATCH_METADATA_KEY, nil)).filter_map do |entry|
          next unless entry.fetch("status") == "authorized"
          Store::AuthorizedOperation.new(invocation_id: entry.fetch("tool_invocation_id"), name: entry.fetch("tool_name"),
            arguments: Phronomy::Values::Immutable.copy(entry.fetch("arguments").compact))
        end.freeze
        @participant = config[:phronomy_execution_participant]
        ref = current.metadata["durable_context_ref"]
        # Only the participant consumes the context of an execution change.
        @durable_context = Phronomy::Values::Immutable.copy(@store.contents.fetch_json(ref)) if @participant && ref
        @thread = Thread.current
        validate_binding!
      end

      def finishing? = !!@finishing

      # Runs current wiring and proves the complete captured change after an
      # ambiguous response. A savepoint never grants publication permission.
      # @api private
      def perform
        raise Phronomy::ConfigurationError, "Execution change is single-use" if @performed
        assert_original_thread!
        @performed = true
        @performing = true
        begin
          perform_once
        ensure
          @performing = false
        end
      end

      # @api private
      def perform_once
        if @prepare_outcome
          @participant.__send__(:commit_prepared_outcome, self)
        elsif @participant
          @participant.commit(self)
        else
          coordinator.atomic { |scope|
            prepare_in(scope)
            commit_in(scope)
          }
        end
        unless @scope&.committed? && @result
          raise Phronomy::Persistence::TransactionError, "Execution change has not committed its outer scope"
        end
        @result
      rescue => error
        raise unless @after && @result && @scope&.outermost?
        outcome = Phronomy::Persistence::SaveOutcome.compare(before: @before, after: @after, original_error: error) do
          coordinator.atomic do |scope|
            @participant&.guard_change(self, scope)
            @store.guard_agents(scope, agent_ids: [agent_id])
            snapshot(scope)
          end
        end
        return @result if outcome.disposition == :committed
        raise error if outcome.disposition == :not_committed
        raise Phronomy::ExecutionRehydrationRequiredError, "Execution change outcome is unknown: #{(outcome.read_error || error).message}"
      ensure
        # A completed synchronous change may remain on a worker's native stack.
        # Release live execution wiring only after commit/readback has finished.
        @agent = @write = @participant = @prepare_outcome = @on_preparation = @on_prepared = nil
      end

      private :perform_once

      # Detached values for an opt-in domain persistence proof. The original
      # synchronous change and participant wiring are never replayable.
      # @api private
      def captured_evidence
        return unless @scope&.outermost? && @before && @after && @result
        {before: Phronomy::Values::Immutable.copy(@before),
         after: Phronomy::Values::Immutable.copy(@after), result: @result}.freeze
      end

      # Agent's complete guarded comparison footprint, shared with explicit
      # persistence-only reconciliation. The caller owns the outer transaction.
      # @api private
      def self.read_agent_evidence(store:, agent_id:, execution_id:, journal_position:, scope:)
        store.participate(scope) do |records|
          root = records.agents.load(agent_id)
          execution = records.executions.load(execution_id)
          journal = records.journals.read(agent_id, after: journal_position,
            limit: [root.journal_position - journal_position, 1].max)
          ref = execution.metadata.dig("execution_extension", "state_ref")
          [root.to_h, execution.to_h, journal.map(&:to_h), ref && records.contents.fetch_json(ref), records.cancellations.requested?(agent_id, execution_id)]
        end
      end

      # Capture the complete pre-state after the participant has acquired its
      # ordered guards, before it changes its own records.
      def prepare_in(scope)
        assert_active_context!
        raise Phronomy::ConfigurationError, "Execution change is single-use" if @scope
        @store.guard_agents(scope, agent_ids: [agent_id])
        @before = snapshot(scope)
        @cancel_requested ||= @store.cancellation_requested?(agent_id: agent_id, execution_id: execution_id, scope: scope)
        @scope = scope
        nil
      end

      # Must be called once in the participant's original synchronous context.
      # No arbitrary execution setter or callback is exposed to the participant.
      def commit_in(scope, state: extension, transfer_receipt: nil, pending: false)
        assert_active_context!
        raise Phronomy::ConfigurationError, "Execution change must use its prepared scope exactly once" unless @scope.equal?(scope) && !@used
        @used = true
        if state && (!extension || state.binding_key != extension.binding_key || state.binding_version != extension.binding_version)
          raise Phronomy::ConfigurationError, "Execution extension identity cannot change"
        end
        raise ArgumentError, "dispatch cannot choose a terminal outcome" if kind == :dispatch && (transfer_receipt || pending)
        raise ArgumentError, "only a control request can transfer responsibility" if transfer_receipt && !control_request
        raise ArgumentError, "pending work requires cancellation or recovery" if pending && !(cancel_requested || recovery_required)
        @store.participate(scope) do |records|
          records.assert_agent_watermark!(agent_id: agent_id, agent_revision: @root.agent_revision, journal_position: @root.journal_position)
          observed = records.executions.load(execution_id)
          unless observed.agent_id == agent_id && observed.execution_revision == @current.execution_revision
            raise Phronomy::Persistence::StateConflictError, "Execution changed before participation"
          end
          if kind == :dispatch
            updated = attach_state(@updated, state)
            records.executions.save(execution_id, expected_revision: @current.execution_revision, execution: updated)
            @result = updated
          else
            @result = @write.call(records, state, transfer_receipt, pending)
          end
        end
        @after = snapshot(scope)
        nil
      end

      # Finalized input material; policies are interpreted by the participant.
      def transfer_context(scope)
        assert_active_context!
        raise ArgumentError, "there is no control request" unless control_request
        @store.participate(scope) do |records|
          manifest = SavedContextReader.manifest_from_ref(@agent, @current.metadata.fetch("manifest_ref"))
          TransferProjection.new.build(request: control_request, manifest: manifest, persistence: records, source_agent: @agent)
        end
      end

      private

      def assert_original_thread!
        raise Phronomy::Persistence::TransactionError, "Execution change belongs to another thread" unless @thread.equal?(Thread.current)
      end

      def assert_active_context!
        assert_original_thread!
        unless @performing
          raise Phronomy::ConfigurationError, "Execution change is outside its active synchronous call"
        end
      end

      # Internal opt-in for native outcome preparation. The participant supplies
      # opaque planned facts; Agent owns its records and the complete save proof.
      def commit_prepared_outcome_in(scope, state:, pending:, state_data:, participation:)
        assert_active_context!
        unless @scope.equal?(scope) && !@used && @prepare_outcome && kind == :terminal
          raise Phronomy::ConfigurationError, "Prepared outcome must use its original scope exactly once"
        end
        @used = true
        if state && (!extension || state.binding_key != extension.binding_key || state.binding_version != extension.binding_version)
          raise Phronomy::ConfigurationError, "Execution extension identity cannot change"
        end
        raise ArgumentError, "pending work requires cancellation or recovery" if pending && !(cancel_requested || recovery_required)
        @store.participate(scope) do |records|
          records.assert_agent_watermark!(agent_id: agent_id, agent_revision: @root.agent_revision, journal_position: @root.journal_position)
          observed = records.executions.load(execution_id)
          unless observed.agent_id == agent_id && observed.execution_revision == @current.execution_revision
            raise Phronomy::Persistence::StateConflictError, "Execution changed before outcome preparation"
          end
          plan = @prepare_outcome.call(records, state, pending)
          @after = plan.after(before: @before, state_data: state_data, participation: participation)
          values = {before: @before, after: @after, result: plan.outcome}.freeze
          preparation = @on_preparation.call(values, plan)
          input = preparation.materialize(persistence: @store)
          @result = input.values.fetch(:result)
          evidence = @on_prepared.call(input)
          unless evidence
            raise Phronomy::Persistence::StateConflictError, "Prepared Agent outcome has no retained proof"
          end
          evidence.__send__(:apply_prepared_in, persistence: @store, scope: scope)
        end
        nil
      end

      def prepared_participation = @before.fetch(1)

      def validate_binding!
        return unless extension
        binding = @participant&.binding
        unless binding && binding.binding_key == extension.binding_key && binding.binding_version == extension.binding_version
          raise Phronomy::ExecutionRehydrationRequiredError, "Execution #{execution_id} needs participant #{extension.binding_key}@#{extension.binding_version}"
        end
      end

      def attach_state(execution, state)
        execution.with(execution_revision: execution.execution_revision,
          metadata: execution.metadata.merge("execution_extension" => state&.to_h).compact)
      end

      def snapshot(scope)
        agent_state = self.class.read_agent_evidence(store: @store, agent_id: agent_id,
          execution_id: execution_id, journal_position: @root.journal_position, scope: scope)
        # A participant may reuse its JSON buffer. Each proof must keep the value
        # observed under these guards, independently of all later reads.
        participation = Phronomy::Values::Immutable.json(@participant&.change_evidence(self, scope))
        [Phronomy::Values::Immutable.copy(agent_state), participation].freeze
      end
    end
  end
end
