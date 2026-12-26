# frozen_string_literal: true

require_relative "../../common/managed_object"

module Phronomy
  module Agent
    # Persists a completed, failed or waiting execution from captured facts.
    # Live state, admission and result delivery stay with ExecutionCoordinator.
    # @api private
    class ExecutionOutcomeCommitter
      include Phronomy::ManagedObject

      TerminalView = Data.define(
        :phase, :output, :usage, :approval_request, :rejected,
        :input_blocked, :output_blocked, :block_error,
        :invocation_error, :handoff, :callback_failure, :source_error, :cancel_requested, :response, :output_contract, :captured_text, :approval_bytes
      ) do
        def initialize(response: nil, output_contract: nil, captured_text: nil, approval_bytes: nil, **values)
          super(**values, response: response, output_contract: output_contract, captured_text: captured_text, approval_bytes: approval_bytes)
        end
      end
      Command = Data.define(
        :execution_id, :fsm_session_id, :expected_execution_revision,
        :root, :journal_records, :execution, :runtime_snapshot,
        :terminal_view, :state_required, :wiring
      ) do
        def standalone_approval_wait?
          state_required && execution.status == :active && terminal_view.phase == :suspended &&
            !wiring[:phronomy_execution_participant] && !terminal_view.handoff &&
            !terminal_view.source_error && !terminal_view.block_error && !terminal_view.invocation_error &&
            !terminal_view.callback_failure && !execution.metadata["reservation"] && !execution.metadata["execution_extension"]
        end
      end
      Outcome = Data.define(
        :type, :execution, :root, :appended_records,
        :result, :error, :approval_request
      )
      ApprovalPreparation = Data.define(:status, :bytes, :request, :error)
      private_constant :ApprovalPreparation

      # @api private
      def initialize(agent:, persistence:)
        @agent = agent
        @persistence = persistence
      end

      # @api private
      def commit_outcome(operation, on_evidence: nil, on_outcome: nil, on_prepared: nil, on_preparation: nil, on_planning: nil, on_observation: nil)
        view = operation.terminal_view
        error = view.callback_failure&.to_stream_callback_error || view.source_error ||
          view.block_error || view.invocation_error
        if !error && !view.rejected && !view.handoff && view.phase != :suspended
          contract = if view.output_contract
            view.output_contract.for_execution(operation.execution)
          elsif operation.execution.metadata["output_contract"]
            OutputContract.restore(operation.execution, @persistence.contents)
          end
          if contract
            begin
              output = contract.validate(view.output, response: view.response, execution_id: operation.execution_id)
              view = view.with(output: output)
              operation = operation.with(terminal_view: view)
            rescue OutputError => validation_error
              error = validation_error
            end
          end
        end
        participant = operation.wiring[:phronomy_execution_participant]
        capture = on_evidence && outcome_evidence_eligible?(operation, error, participant)
        prepared = capture && (participant ? participant.respond_to?(:commit_prepared_outcome, true) :
          on_prepared && !error && operation.standalone_approval_wait?)
        writes = [] if capture || on_observation
        change = nil
        prepare = terminal_plan_builder(operation, error) if prepared
        approval_selection = native_approval_selection(operation) if participant && prepared && !error && view.phase == :suspended
        prepare_approval = -> { prepare_participant_approval(view.approval_request) } if participant && !prepared && !error && view.phase == :suspended
        capture_preparation = preparation_collector(participant, on_preparation) if participant && prepared
        publish = if prepared
          lambda do |input|
            on_prepared&.call(input)
            on_outcome&.call(input.values.fetch(:result))
            evidence = input.materialize(persistence: @agent.persistence)
            on_evidence.call(evidence) if evidence
            evidence
          end
        end
        change = ExecutionChange.new(agent: @agent, current: operation.execution,
          root: operation.root, kind: :terminal, terminal: view, config: operation.wiring,
          prepare_outcome: prepare, on_preparation: capture_preparation, on_prepared: publish,
          on_planning: on_planning, on_partial: on_preparation, approval_selection: approval_selection,
          prepare_approval: prepare_approval) do |tx, state, receipt, pending, approval|
          outcome = if pending
            waiting = operation.execution.with(metadata: extension_metadata(operation.execution, state).merge(
              "cancellation_requested" => change.cancel_requested || operation.execution.metadata["cancellation_requested"] == true
            ))
            save_execution(tx, operation.execution, waiting)
            Outcome.new(type: :coordination_wait, execution: waiting, root: operation.root,
              appended_records: [].freeze, result: nil,
              error: approval&.error || error || Phronomy::ExecutionRehydrationRequiredError.new("Execution retains unfinished participant work"), approval_request: nil)
          else
            raise error if error.is_a?(Phronomy::ExecutionRehydrationRequiredError)
            records = writes ? TerminalPersistenceEvidence.recording_scope(tx, writes) : tx
            commit_participant_terminal(records, operation, state, receipt, error, approval)
          end
          if on_observation
            # Retain computed facts before later participant evidence/readback
            # can fail. These facts alone never establish a committed result.
            on_outcome&.call(outcome)
            on_observation.call(TerminalPersistenceEvidence.execution_observation(outcome, writes,
              cancellation_requested: change.cancel_requested), cancellation_requested: change.cancel_requested)
          end
          outcome
        end
        (capture && !prepared) ? perform_with_evidence(change, writes, on_evidence, on_outcome, participant) : change.perform
      end

      # Build a separate terminal transition from the actual guarded state.
      # Reuse encoded call records without consulting provider objects again.
      def cancelled_wait_plan(records, command, evidence, saved:)
        wait = evidence.outcome
        if saved
          execution = wait.execution
          root = wait.root
        else
          # The final approval record and its content were never published.
          staged = wait.execution.working_records
          raise Phronomy::Error, "Missing staged approval record" unless staged.last&.kind == :approval_required
          execution = command.execution.with(execution_revision: command.expected_execution_revision,
            working_records: staged[0...-1], llm_calls: wait.execution.llm_calls)
          root = command.root
        end
        operation = command.with(root: root, execution: execution,
          runtime_snapshot: {llm_results: [], runtime_events: [], active_call: nil})
        error = Phronomy::CancellationError.new("Agent execution cancelled during approval")
        plan = prepare_terminal_outcome(records, operation, nil, false, error, true)
        return plan if saved

        writes = evidence.content_writes[0...-1]
        unless evidence.content_writes.last&.reference == staged.last.content_ref
          raise Phronomy::Error, "Approval content does not match the staged request"
        end
        OutcomeWritePlan.new(outcome: plan.outcome, writes: writes + plan.writes)
      end

      private

      def prepare_participant_approval(request)
        bytes = serialize_approval_request(request).freeze
        prepared = ToolApprovalRequest.from_h(Phronomy::CanonicalJSON.load(bytes))
        unless approval_subject(prepared) == approval_subject(request) &&
            prepared.items.all? { |item| [item.arguments, item.facts, item.metadata].all?(Hash) }
          raise Phronomy::ConfigurationError, "Prepared approval does not match the original request"
        end
        ApprovalPreparation.new(status: :ready, bytes: bytes, request: prepared, error: nil)
      rescue Phronomy::Values::Serializable::DuplicateKeyError
        ApprovalPreparation.new(status: :invalid, bytes: nil, request: nil, error: ToolApprovalRequest.duplicate_display_error)
      rescue => error
        ApprovalPreparation.new(status: :unavailable, bytes: nil, request: nil, error: error)
      end

      def approval_subject(request)
        [request.id, request.execution_id, request.items.map { |item|
          [item.tool_invocation_id, item.tool_call_id, item.tool_name, item.origin]
        }]
      end

      def commit_participant_terminal(records, operation, state, receipt, error, approval)
        if approval&.bytes
          operation = operation.with(terminal_view: operation.terminal_view.with(approval_request: approval.request, approval_bytes: approval.bytes))
        end
        error = case approval&.status
        when :invalid then approval.error
        when :unavailable then unavailable_approval_failure(approval.error)
        else error
        end
        commit_terminal(records, operation, state, receipt, error)
      end

      def unavailable_approval_failure(error)
        raise Phronomy::ConfigurationError.new("Approval display preparation failed",
          code: "agent.approval_preparation_failed"), cause: error
      rescue Phronomy::ConfigurationError => failure
        failure
      end

      # Keep retained preparation independent of the synchronous transaction's
      # call frame, including the original thread-bound ExecutionChange.
      def terminal_plan_builder(operation, error)
        view = operation.terminal_view
        if !error && !view.handoff && view.phase != :suspended && String === view.output
          # A plain text value has known bytes already, even when its caller
          # later mutates it. Opaque conversion keeps its original method and
          # identity until an authorized first attempt. Keep ordinary output
          # identity separate from the value supplied to persistence.
          text = built_in_text(view.output)
          operation = operation.with(terminal_view: view.with(captured_text: text)) if text
        end
        ->(records, state, pending, cancelled) { prepare_terminal_outcome(records, operation, state, pending, error, cancelled) }
      end

      # This runs on the retained worker after the exact parent and child
      # observations, before native selection decides whether to keep custody.
      def native_approval_selection(operation)
        view = operation.terminal_view
        lambda do |subject|
          bytes = serialize_approval_request(view.approval_request).freeze
          bound = operation.with(terminal_view: view.with(approval_bytes: bytes))
          [subject, terminal_plan_builder(bound, nil)]
        rescue Phronomy::Values::Serializable::DuplicateKeyError
          error = ToolApprovalRequest.duplicate_display_error
          # An unresolved child keeps the parent held; the error grants no
          # authority to acknowledge or release unfinished child work.
          [subject.with(finishing: true, recovery_required: true), terminal_plan_builder(operation, error)]
        end
      end

      def built_in_text(value)
        return if Kernel.instance_method(:frozen?).bind_call(value)
        # Class lookup cannot invoke an application's respond_to_missing? before
        # native selection. Frozen strings already preserve their original bytes.
        lookup = Kernel.instance_method(:singleton_class).bind_call(value)
        method = Module.instance_method(:public_instance_method).bind_call(lookup, :to_s)
        String.new(value).freeze if method.owner == String
      rescue NameError
        nil
      end

      def preparation_collector(participant, collector)
        lambda do |values, plan|
          preparation = OutcomePreparation.new(values, plan.writes, journal_records: plan.journal_records,
            persistence: @persistence, participant: participant)
          collector&.call(preparation)
          preparation
        end
      end

      def outcome_evidence_eligible?(operation, error, participant)
        return false unless operation.state_required && !operation.terminal_view.handoff
        if participant
          %i[active suspended].include?(operation.execution.status) && participant.respond_to?(:outcome_recovery_supported?, true) &&
            participant.send(:outcome_recovery_supported?, execution: operation.execution, persistence: @persistence)
        elsif operation.terminal_view.phase == :suspended
          !error && operation.standalone_approval_wait?
        else
          operation.execution.status == :active && !error.is_a?(Phronomy::ExecutionRehydrationRequiredError) &&
            !operation.execution.metadata["execution_extension"]
        end
      end

      def perform_with_evidence(change, writes, collector, outcome_collector, participant)
        result = change.perform
      rescue => original_error
        begin
          publish_evidence(change, writes, collector, outcome_collector, participant)
        rescue => capture_error
          begin
            Phronomy::RuntimeSettings.current.logger&.warn(
              "[Phronomy] Agent outcome evidence collector failed: #{capture_error.class}: #{capture_error.message}"
            )
          rescue
            nil
          end
        end
        raise original_error
      else
        # Collector failure after a successful commit propagates; the collector
        # must not interpret its own failure as proof that persistence failed.
        publish_evidence(change, writes, collector, outcome_collector, participant)
        result
      end

      def publish_evidence(change, writes, collector, outcome_collector, participant)
        values = change.captured_evidence
        outcome_collector&.call(values.fetch(:result)) if values
        evidence = TerminalPersistenceEvidence.capture(change, writes, persistence: @agent.persistence, participant: participant)
        collector.call(evidence) if evidence
      end

      def prepare_terminal_outcome(records, operation, state, pending, error, cancellation_requested)
        contents = OutcomeWritePlan::Contents.new(records.contents, write_class: TerminalPersistenceEvidence::ContentWrite)
        view = OutcomeWritePlan::ContentView.new(contents: contents)
        outcome = if pending
          waiting = operation.execution.with(metadata: extension_metadata(operation.execution, state).merge(
            "cancellation_requested" => cancellation_requested || operation.execution.metadata["cancellation_requested"] == true
          ))
          Outcome.new(type: :coordination_wait, execution: waiting, root: operation.root,
            appended_records: [].freeze, result: nil,
            error: error || Phronomy::ExecutionRehydrationRequiredError.new("Execution retains unfinished participant work"), approval_request: nil)
        else
          raise error if error.is_a?(Phronomy::ExecutionRehydrationRequiredError)
          commit_terminal(view, operation, state, nil, error, prepare: true)
        end
        journal_records = operation.journal_records + outcome.appended_records if outcome.type == :completed
        OutcomeWritePlan.new(outcome: outcome, writes: contents.writes, journal_records: journal_records)
      end

      def commit_terminal(tx, operation, state, receipt, error, prepare: false)
        view = operation.terminal_view
        if !error && view.phase == :suspended
          suspended = encode_suspension(tx, operation)
          if suspended
            suspended = with_extension(suspended, state)
            save_execution(tx, operation.execution, suspended) unless prepare
            root = prepare ? suspended_root(operation.root) : save_suspended_root(tx, operation.root)
            return Outcome.new(type: :suspended, execution: suspended, root: root,
              appended_records: [].freeze,
              result: result_base(suspended, root).merge(suspended: true, approval_request: view.approval_request).freeze,
              error: nil, approval_request: view.approval_request)
          end
          error = ToolApprovalRequest.duplicate_display_error
        end
        records, execution = if error
          encode_failure(tx, operation, error)
        elsif view.handoff
          raise Phronomy::ConfigurationError, "Control transfer needs a transaction participant" unless receipt
          encode_transfer(tx, operation, receipt)
        else
          encode_completion(tx, operation, state: state, prepare: prepare)
        end
        finish_terminal(tx, operation, state, records, execution, error, prepare: prepare)
      end

      def finish_terminal(tx, operation, state, records, execution, error, prepare:)
        view = operation.terminal_view
        execution = with_extension(execution, state)
        appended = prepare ? records.each_with_index.map { |record, index| record.with_sequence(operation.root.journal_position + index + 1) } : append_journal(tx, operation.root, records)
        save_execution(tx, operation.execution, execution) unless prepare
        root = prepare ? terminal_root(operation.root, appended) : save_terminal_root(tx, operation.root, appended)
        if error
          Outcome.new(type: :failed, execution: execution, root: root, appended_records: appended.freeze,
            result: nil, error: error, approval_request: nil)
        elsif view.handoff
          Outcome.new(type: :handed_off, execution: execution, root: root, appended_records: appended.freeze,
            result: result_base(execution, root).freeze, error: nil, approval_request: nil)
        else
          messages = transcript_messages(root, operation.journal_records + appended, persistence: tx) unless prepare
          completed_outcome(view, execution, root, appended, messages)
        end
      end

      def extension_metadata(execution, state)
        execution.metadata.merge("execution_extension" => state&.to_h).compact
      end

      def with_extension(execution, state)
        execution.with(execution_revision: execution.execution_revision, metadata: extension_metadata(execution, state))
      end

      def encode_transfer(tx, operation, receipt)
        request = operation.terminal_view.handoff
        unless receipt.fetch("target_agent_id") == request.target_agent_id &&
            !receipt.fetch("target_execution_id").to_s.empty? && !receipt.fetch("context_ref").to_s.empty?
          raise Phronomy::Persistence::StateConflictError, "Control transfer receipt mismatch"
        end
        current = operation.execution
        encoded, calls = encode_runtime_records(tx, operation, context_candidate: false)
        audit_ref = tx.contents.put_json("target_agent_id" => request.target_agent_id,
          "responsibility" => request.responsibility, "selection" => request.selection.transform_keys(&:to_s))
        audit = JournalRecord.new(agent_id: @agent.agent_id, execution_id: current.execution_id,
          llm_call_id: request.llm_call_id, kind: :execution_handed_off, channel: :audit,
          content_ref: audit_ref, context_generation: operation.root.transcript_generation, context_candidate: false,
          metadata: {"target_agent_id" => request.target_agent_id, "handoff_tool_call_id" => request.tool_call_id}.compact)
        updated = current.with(status: :handed_off, phase: :handed_off, working_records: [],
          llm_calls: current.llm_calls + calls, approval_request: nil, terminal_reason: "handed_off",
          metadata: current.metadata.merge("transfer_receipt" => receipt))
        [current.working_records + encoded + [audit], updated]
      end

      def encode_suspension(tx, operation)
        current = operation.execution
        request = operation.terminal_view.approval_request
        begin
          approval_bytes = operation.terminal_view.approval_bytes || serialize_approval_request(request)
        rescue Phronomy::Values::Serializable::DuplicateKeyError
          # The public synchronous participant already selected a wait plan.
          raise if operation.wiring[:phronomy_execution_participant]
          return
        end
        encoded_records, call_records = encode_runtime_records(tx, operation, context_candidate: true)
        request_ref = tx.contents.put(approval_bytes, canonicalization_version: Phronomy::CanonicalJSON::VERSION)
        approval_record = JournalRecord.new(
          agent_id: @agent.agent_id,
          execution_id: current.execution_id,
          kind: :approval_required,
          channel: :approval,
          content_ref: request_ref,
          context_generation: operation.root.transcript_generation,
          context_candidate: false
        )
        current.with(
          status: :suspended,
          phase: :approval,
          working_records: current.working_records + encoded_records + [approval_record],
          llm_calls: current.llm_calls + call_records,
          approval_request: Phronomy::CanonicalJSON.load(approval_bytes)
        )
      end

      def serialize_approval_request(request)
        payload = Phronomy::Values::Serializable.convert(request.persistence_payload,
          unsupported_message: "unsupported approval request value", reject_duplicate_keys: true)
        Phronomy::CanonicalJSON.dump(payload)
      end

      def encode_completion(tx, operation, state:, prepare:)
        current = operation.execution
        view = operation.terminal_view
        encoded_records, call_records = encode_runtime_records(tx, operation, context_candidate: true)
        structured = current.metadata.key?("output_contract") && !view.rejected
        text = if structured
          JSON.generate(view.output)
        else
          begin
            view.captured_text || view.output.to_s
          rescue => error
            raise unless prepare && !view.rejected
            # Only the failed projection may be supplied. Earlier work already
            # chose record identities, timestamps and exact content bytes.
            prefix = OutcomeTextProjection.new(committer: self, operation: operation, state: state,
              records: encoded_records, calls: call_records, writes: tx.contents.writes)
            raise OutcomeTextProjection::Required.new(prefix), cause: error
          end
        end
        output_ref = tx.contents.put_text(text)
        output_metadata = structured ? {"result_format" => "json", "raw_output_ref" => tx.contents.put_text(view.response.content)} : {}
        complete_encoded_records(operation, encoded_records, call_records, output_ref, output_metadata)
      end

      # Finish the native text suffix from captured records without a transaction,
      # an application output conversion, a policy callback or an external effect.
      def finish_supplied_output(prefix, text)
        contents = OutcomeWritePlan::Contents.new(nil, write_class: TerminalPersistenceEvidence::ContentWrite)
        view = OutcomeWritePlan::ContentView.new(contents: contents)
        operation = prefix.operation.with(terminal_view: prefix.operation.terminal_view.with(output: text))
        records, execution = complete_encoded_records(operation, prefix.records, prefix.calls, contents.put_text(text),
          {"outcome_text_source" => "application"})
        outcome = finish_terminal(view, operation, prefix.state, records, execution, nil, prepare: true)
        OutcomeWritePlan.new(outcome: outcome, writes: prefix.writes + contents.writes,
          journal_records: operation.journal_records + outcome.appended_records)
      end

      def complete_encoded_records(operation, encoded_records, call_records, output_ref, output_metadata)
        current = operation.execution
        view = operation.terminal_view
        records = current.working_records + encoded_records + completion_records(operation, output_ref)
        completed = current.with(
          status: view.rejected ? :rejected : :completed,
          phase: :completed,
          working_records: [],
          llm_calls: current.llm_calls + call_records,
          approval_request: nil,
          result_ref: output_ref,
          metadata: current.metadata.merge(output_metadata),
          terminal_reason: view.rejected ? "rejected" : "completed"
        )
        [records, completed]
      end

      def completion_records(operation, output_ref)
        final_output = JournalRecord.new(
          agent_id: @agent.agent_id,
          execution_id: operation.execution.execution_id,
          kind: :final_output,
          channel: :audit,
          role: :assistant,
          content_ref: output_ref,
          context_generation: operation.root.transcript_generation,
          context_candidate: false
        )
        completed = JournalRecord.new(
          agent_id: @agent.agent_id,
          execution_id: operation.execution.execution_id,
          kind: operation.terminal_view.rejected ? :execution_rejected : :execution_completed,
          channel: :audit,
          content_ref: output_ref,
          context_generation: operation.root.transcript_generation,
          context_candidate: false
        )
        [final_output, completed]
      end

      def encode_failure(tx, operation, error)
        current = operation.execution
        terminal_status = ExecutionFailure.status_for(error)
        diagnostic_for = confirmed_failure_diagnostic(error) if terminal_status == :failed && !error.is_a?(OutputError)
        encoded_records, call_records = encode_runtime_records(tx, operation, context_candidate: false, &diagnostic_for)
        diagnostic = if diagnostic_for
          diagnostic_for.call(error)
        elsif error.is_a?(OutputError)
          error.diagnostic
        else
          Phronomy::Error.diagnostic(error)
        end
        error_ref = tx.contents.put_json(diagnostic)
        records = failure_records(operation, encoded_records, terminal_status, error_ref)
        failed = current.with(
          status: terminal_status,
          phase: terminal_status,
          working_records: [],
          llm_calls: current.llm_calls + call_records,
          error_ref: error_ref,
          terminal_reason: error.class.name
        )
        [records, failed]
      end

      def confirmed_failure_diagnostic(error)
        diagnostic = nil
        lambda do |call_error|
          if error.equal?(call_error)
            diagnostic ||= failure_diagnostic(error)
          else
            Phronomy::Error.diagnostic(call_error)
          end
        end
      end

      def failure_diagnostic(error)
        Phronomy::Error.diagnostic(error)
      rescue
        # Failure is already established. Persist the known class and the
        # absence of its report without asking the original exception again.
        {"class" => error.class.name, "diagnostic_status" => "unavailable"}
      end

      def failure_records(operation, encoded_records, status, error_ref)
        audit_records = (operation.execution.working_records + encoded_records).map do |record|
          JournalRecord.from_h(record.to_h.merge("context_candidate" => false))
        end
        audit_records << JournalRecord.new(
          agent_id: @agent.agent_id,
          execution_id: operation.execution.execution_id,
          kind: ExecutionFailure.journal_kind_for(status),
          channel: :audit,
          content_ref: error_ref,
          context_generation: operation.root.transcript_generation,
          context_candidate: false
        )
      end

      def encode_runtime_records(tx, operation, context_candidate:, &diagnostic)
        RuntimeRecordEncoder.encode(operation.execution,
          agent_id: @agent.agent_id, tx: tx, snapshot: operation.runtime_snapshot,
          context_candidate: context_candidate, agent_root: operation.root, &diagnostic)
      end

      def append_journal(tx, root, records)
        tx.journals.append(root.agent_id,
          expected_position: root.journal_position, records: records)
      end

      def save_execution(tx, current, updated)
        tx.executions.save(current.execution_id,
          expected_revision: current.execution_revision, execution: updated)
      end

      def save_suspended_root(tx, root)
        updated = suspended_root(root)
        tx.agents.save(root.agent_id, expected_revision: root.agent_revision, root: updated)
        updated
      end

      def save_terminal_root(tx, root, appended)
        updated = terminal_root(root, appended)
        tx.agents.save(root.agent_id, expected_revision: root.agent_revision, root: updated)
        updated
      end

      def suspended_root(root)
        root.with(agent_revision: root.agent_revision + 1, lifecycle_status: :suspended)
      end

      def terminal_root(root, appended)
        root.with(
          agent_revision: root.agent_revision + 1,
          context_revision: root.context_revision + (appended.any?(&:context_candidate) ? 1 : 0),
          journal_position: root.journal_position + appended.length,
          lifecycle_status: :idle
        )
      end

      def completed_outcome(view, execution, root, appended, messages)
        result = result_base(execution, root).merge(
          output: view.output,
          raw_output: (execution.metadata["result_format"] == "json") ? view.response.content : nil,
          rejected: view.rejected || nil,
          usage: view.usage,
          messages: messages
        ).compact
        Outcome.new(type: :completed, execution: execution, root: root,
          appended_records: Array(appended).freeze,
          result: result.freeze, error: nil, approval_request: nil)
      end

      def transcript_messages(root, journal_records, persistence: @persistence)
        materializer = RuntimeInput.new(
          agent: @agent,
          persistence: persistence
        )
        materializer.materialize_transcript(root: root, records: journal_records)
      end

      def result_base(execution, root)
        {
          agent_id: root.agent_id,
          execution_id: execution.execution_id,
          agent_revision: root.agent_revision,
          context_revision: root.context_revision,
          journal_position: root.journal_position
        }
      end
    end
  end
end
