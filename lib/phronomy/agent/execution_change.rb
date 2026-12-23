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
      def initialize(agent:, current:, root:, kind:, updated: nil, terminal: nil, config: {}, prepare_outcome: nil, on_preparation: nil, on_prepared: nil, on_planning: nil, on_partial: nil, approval_selection: nil, prepare_approval: nil, &write)
        @agent, @store, @current, @root = agent, agent.persistence, current, root
        @coordinator = @store.coordinator
        @kind, @updated, @write = kind, updated, write
        @prepare_outcome, @on_preparation, @on_prepared = prepare_outcome, on_preparation, on_prepared
        @on_planning, @on_partial, @approval_selection = on_planning, on_partial, approval_selection
        @prepare_approval = prepare_approval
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
        # The public participant receives its durable context. Native terminal
        # planning never allocates a new child, so it consumes no dispatch context.
        @durable_context = Phronomy::Values::Immutable.copy(@store.contents.fetch_json(ref)) if @participant && ref && !@prepare_outcome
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
        if @prepare_outcome && !@participant
          coordinator.atomic { |scope| prepare_standalone_wait(scope) }
        elsif @prepare_outcome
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
        @agent = @write = @participant = @prepare_outcome = @on_preparation = @on_prepared = @on_planning = @on_partial = @approval_selection = nil
        @prepare_approval = @prepared_approval = nil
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

      # Validate one approval display before the participant chooses an outcome.
      # The caller must hold its domain guards and use the original outer scope.
      # @return [Symbol] :not_requested, :ready, :invalid, or :unavailable
      # @api public
      def prepare_approval_in(scope)
        assert_prepared_scope!(scope)
        return :not_requested unless @prepare_approval
        return @prepared_approval.status if @prepared_approval
        unless scope.outermost?
          raise Phronomy::Persistence::TransactionError, "Approval preparation requires the original outer transaction"
        end
        @store.participate(scope) do |records|
          assert_current_execution!(records)
          evidence = Phronomy::Values::Immutable.json(@participant.change_evidence(self, scope))
          unless evidence == @before.last
            raise Phronomy::Persistence::StateConflictError, "Participant evidence changed before approval preparation"
          end
          @prepared_approval = @prepare_approval.call
        end
        @finishing = true if @prepared_approval.status == :invalid
        @recovery_required = true if @prepared_approval.error
        @prepared_approval.status
      end

      # Must be called once in the participant's original synchronous context.
      # No arbitrary execution setter or callback is exposed to the participant.
      def commit_in(scope, state: extension, transfer_receipt: nil, pending: false, fail_unavailable_approval: false)
        assert_prepared_scope!(scope)
        @used = true
        if state && (!extension || state.binding_key != extension.binding_key || state.binding_version != extension.binding_version)
          raise Phronomy::ConfigurationError, "Execution extension identity cannot change"
        end
        raise ArgumentError, "dispatch cannot choose a terminal outcome" if kind == :dispatch && (transfer_receipt || pending)
        raise ArgumentError, "only a control request can transfer responsibility" if transfer_receipt && !control_request
        raise ArgumentError, "pending work requires cancellation or recovery" if pending && !(cancel_requested || recovery_required)
        unavailable = @prepared_approval&.status == :unavailable
        if fail_unavailable_approval && (!unavailable || pending)
          raise ArgumentError, "only an unavailable approval can be explicitly completed as a failure"
        end
        raise @prepared_approval.error if unavailable && !pending && !fail_unavailable_approval
        @store.participate(scope) do |records|
          assert_current_execution!(records)
          if kind == :dispatch
            updated = attach_state(@updated, state)
            records.executions.save(execution_id, expected_revision: @current.execution_revision, execution: updated)
            @result = updated
          else
            @result = @write.call(records, state, transfer_receipt, pending, @prepared_approval)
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

      def assert_prepared_scope!(scope)
        assert_active_context!
        unless @scope&.equal?(scope) && !@used
          raise Phronomy::ConfigurationError, "Execution change must use its prepared scope exactly once"
        end
      end

      def assert_current_execution!(records)
        records.assert_agent_watermark!(agent_id: agent_id, agent_revision: @root.agent_revision, journal_position: @root.journal_position)
        observed = records.executions.load(execution_id)
        unless observed.agent_id == agent_id && observed.execution_revision == @current.execution_revision
          raise Phronomy::Persistence::StateConflictError, "Execution changed before participation"
        end
      end

      def assert_original_thread!
        raise Phronomy::Persistence::TransactionError, "Execution change belongs to another thread" unless @thread.equal?(Thread.current)
      end

      def assert_active_context!
        assert_original_thread!
        unless @performing
          raise Phronomy::ConfigurationError, "Execution change is outside its active synchronous call"
        end
      end

      # Capture the validated native subject before the first guard/read. The
      # recovery lane retains neither this thread-bound change nor its scope.
      def prepared_outcome_planning(read_facts:, select_plan:)
        assert_active_context!
        unless @prepare_outcome && kind == :terminal && !@used
          raise Phronomy::ConfigurationError, "Expected one native terminal preparation"
        end
        @used = true
        subject = OutcomePlanning::Subject.new(agent_id: agent_id, execution_id: execution_id,
          extension: extension, cancel_requested: cancel_requested, recovery_required: recovery_required, finishing: finishing?)
        planning = OutcomePlanning.new(subject, root: @root, current: @current, store: @store,
          participant: @participant, prepare_outcome: @prepare_outcome, on_preparation: @on_preparation, on_partial: @on_partial, read_facts: read_facts, select_plan: select_plan, approval_selection: @approval_selection)
        @on_planning&.call(planning)
        planning
      end

      # Stage the complete wait before the first write, including on rollback.
      def prepare_standalone_wait(scope)
        prepare_in(scope)
        assert_prepared_scope!(scope)
        @used = true
        plan = @store.participate(scope) do |records|
          assert_current_execution!(records)
          @prepare_outcome.call(records, nil, false, @cancel_requested)
        end
        input = TerminalPersistenceEvidence::CapturedInput.standalone(plan, before: @before, persistence: @store)
        apply_prepared_outcome_in(scope, input)
      end

      def apply_prepared_outcome_in(scope, input)
        assert_active_context!
        @scope = scope
        @before, @after, @result = input.values.fetch_values(:before, :after, :result)
        evidence = @on_prepared.call(input)
        unless evidence
          raise Phronomy::Persistence::StateConflictError, "Prepared Agent outcome has no retained proof"
        end
        evidence.__send__(:apply_prepared_in, persistence: @store, scope: scope)
      end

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
