# frozen_string_literal: true

require_relative "../../execution/concurrency/worker_input_restricted"

require "securerandom"
require "time"

module Phronomy
  module Agent
    # Admits and prepares an execution, or replays its saved preparation inputs.
    # Runtime admission, live-state application and result delivery stay with
    # the execution owner. Per-operation state is kept in local variables.
    # @api private
    class InitialPreparation
      include Phronomy::Concurrency::WorkerInputRestricted

      Command = Data.define(
        :root, :journal_records, :input, :config, :preparation_replayable
      )
      RecoveryCommand = Data.define(:execution, :root, :journal_records)
      Result = Data.define(
        :execution, :root, :runtime_projection, :filtered_input,
        :config, :appended_records, :error, :admission_outcome
      )

      # @api private
      def initialize(agent:, persistence:, owner: nil)
        @agent = agent
        @persistence = persistence
        @owner = owner
      end

      # @api private
      def prepare(operation)
        begin
          raw_message = @agent.send(:extract_message, operation.input)
        rescue => error
          rejection = ExecutionRejectedError.from_error(error, agent_id: @agent.agent_id,
            execution_id: operation.config[:phronomy_exact_observers] && operation.config[:phronomy_reserved_execution_id])
          return unadmitted_result(operation, rejection, :not_established)
        end

        begin
          execution, active_root = admit_execution(
            raw_message,
            root: operation.root,
            mode: (operation.config[:phronomy_recovery_mode] || :invoke).to_sym,
            config: operation.config,
            preparation_replayable: operation.preparation_replayable
          )
        rescue ExecutionRejectedError => error
          raise if @owner&.save_entered?
          return unadmitted_result(operation, error, :not_established)
        rescue Phronomy::AgentBusyError => error
          raise if @owner&.save_entered?
          # A durable nonterminal execution keeps Runtime admission fail-closed
          # until recovery can establish its lineage, including after F4 loss.
          return unadmitted_result(operation, error, :recovery_required)
        rescue Phronomy::Persistence::ConflictError,
          Phronomy::Persistence::NotFoundError,
          Phronomy::Persistence::SerializationError,
          ArgumentError,
          Phronomy::ConfigurationError => error
          raise if @owner&.save_entered?
          return unadmitted_result(operation, error, :not_established)
        rescue => error
          raise if @owner
          return unadmitted_result(operation, error, :outcome_unknown)
        end

        prepare_admitted(
          input: operation.input,
          config: operation.config,
          execution: execution,
          active_root: active_root,
          journal_records: operation.journal_records
        )
      end

      # @api private
      def recover(operation)
        execution = operation.execution
        unless execution.metadata["preparation_replayable"] == true
          raise Phronomy::ExecutionRehydrationRequiredError,
            "execution #{execution.execution_id} has no replay-safe initial preparation contract"
        end

        input = @persistence.contents.fetch_text(execution.metadata.fetch("current_input_ref"))
        config = recovered_config(execution)
        prepare_admitted(
          input: input,
          config: config,
          execution: execution,
          active_root: operation.root,
          journal_records: operation.journal_records
        )
      end

      # Continue one captured save; completed preparation callbacks never run again.
      def continue(checkpoint)
        evidence = checkpoint.fetch(:evidence)
        case evidence.stage
        when :admission
          prepare_admitted(input: @owner.command.input, config: @owner.command.config,
            execution: evidence.execution, active_root: evidence.next_root,
            journal_records: @owner.command.journal_records)
        when :activation
          begin
            materialize_preparation(evidence.execution, evidence.next_root,
              checkpoint.fetch(:manifest), checkpoint.fetch(:manifest_ref),
              checkpoint.fetch(:filtered_input), checkpoint.fetch(:config))
          rescue => error
            preparation_failure_result(evidence.execution, evidence.next_root,
              checkpoint.fetch(:config), error)
          end
        when :failure
          failure_result(evidence.execution, evidence.next_root, evidence.appended_records,
            checkpoint.fetch(:config), checkpoint.fetch(:error))
        end
      end

      def stop(checkpoint, error, before: false)
        evidence = checkpoint.fetch(:evidence)
        execution = before ? AgentExecution.from_h(evidence.before.fetch(:execution)) : evidence.execution
        root = before ? evidence.root : evidence.next_root
        preparation_failure_result(execution, root, @owner.command.config, error)
      end

      private

      def unadmitted_result(operation, error, outcome)
        Result.new(
          execution: nil,
          root: operation.root,
          runtime_projection: nil,
          filtered_input: nil,
          config: operation.config,
          appended_records: [].freeze,
          error: error,
          admission_outcome: outcome
        )
      end

      def prepare_admitted(input:, config:, execution:, active_root:, journal_records:)
        current_execution = execution
        begin
          @owner&.preparation_started!
          # Legacy executions acquire a limit at their first resumed preparation.
          current_execution = @owner ? execution : execution.with(
            execution_revision: execution.execution_revision,
            metadata: execution.metadata.merge(IterationBudget::LIMIT_KEY =>
              IterationBudget.limit_for(execution, default: @agent.class.max_iterations))
          )
          IterationBudget.check!(current_execution, default: @agent.class.max_iterations)
          filtered_input = filter_input(input, config)
          @owner.filtered_input = filtered_input if @owner
          staged = stage_filtered_input(current_execution, active_root, filtered_input)
          assembler, prepared = prepare_context(staged, active_root, filtered_input, config, journal_records)
          active_execution, manifest, manifest_ref = commit_preparation(
            staged, active_root, assembler, prepared
          )
          current_execution = active_execution
          materialize_preparation(active_execution, active_root, manifest, manifest_ref,
            filtered_input, config)
        rescue => error
          raise if @owner&.save_entered?
          preparation_failure_result(current_execution, active_root, config, error)
        end
      end

      def materialize_preparation(execution, root, manifest, manifest_ref, filtered_input, config)
        @owner&.controls&.check_start!
        @agent.send(:check_cancellation!, config, "invocation cancelled before initial activation")
        projection = RuntimeInput.new(agent: @agent, persistence: @persistence)
          .materialize(manifest: manifest, manifest_ref: manifest_ref)
        Result.new(execution: execution, root: root, runtime_projection: projection,
          filtered_input: filtered_input, config: config, appended_records: [].freeze,
          error: nil, admission_outcome: :active)
      end

      def filter_input(input, config)
        @agent.send(:check_cancellation!, config, "invocation cancelled before input filtering")
        filtered = @agent.send(:run_input_filters!, input)
        @agent.send(:check_cancellation!, config, "invocation cancelled before context assembly")
        filtered
      end

      def stage_filtered_input(execution, root, filtered_input)
        message = @agent.send(:extract_message, filtered_input)
        # Content-addressed source material may precede Policy. Mutable execution
        # and Agent records are only advanced by the later commit transaction.
        filtered_ref = @persistence.contents.put_text(message)
        record = JournalRecord.new(
          agent_id: @agent.agent_id,
          execution_id: execution.execution_id,
          kind: :external_message,
          channel: :external,
          role: :user,
          content_ref: filtered_ref,
          context_generation: root.transcript_generation,
          context_candidate: true,
          metadata: {"handoff_policy_category" => "current_request"}
        )
        execution.with(
          execution_revision: execution.execution_revision,
          working_records: execution.working_records + [record],
          metadata: execution.metadata.merge(
            "current_input_ref" => filtered_ref,
            "current_input_record_id" => record.record_id
          )
        )
      end

      def prepare_context(staged, root, input, config, journal_records)
        assembler = ContextPreparation.new(
          agent: @agent, persistence: @persistence, journal_records: journal_records
        )
        prepared = assembler.prepare_initial(
          input: input,
          agent_root: root,
          execution: staged,
          config: config,
          patch: @agent.send(:run_before_llm_input_hooks, call_sequence: 1, config: config)
        )
        @agent.send(:check_cancellation!, config, "invocation cancelled after context policy")
        [assembler, prepared]
      end

      def commit_preparation(staged, root, assembler, prepared)
        return commit_captured_preparation(staged, root, prepared) if @owner&.capture_supported?
        active = manifest = manifest_ref = nil
        @persistence.transaction do |tx|
          assert_local_durable_base!(tx, root)
          manifest, manifest_ref = Phronomy::Context::Assembly.new.store(prepared, contents: tx.contents,
            response_schema_ref: OutputContract.response_schema_ref(staged.metadata))
          active = execution_with_initial_manifest(staged, manifest_ref)
          tx.executions.save(
            staged.execution_id,
            expected_revision: staged.execution_revision,
            execution: active
          )
        end
        [active, manifest, manifest_ref]
      end

      def commit_captured_preparation(staged, root, prepared)
        @owner.begin_stage(:activation)
        contents = InitialPersistenceEvidence::Contents.new(@persistence.contents)
        manifest, manifest_ref = Phronomy::Context::Assembly.new.store(prepared, contents: contents,
          response_schema_ref: OutputContract.response_schema_ref(staged.metadata))
        active = execution_with_initial_manifest(staged, manifest_ref)
        @persistence.coordinator.atomic do |scope|
          evidence = InitialPersistenceEvidence.capture(stage: :activation, persistence: @persistence,
            scope: scope, root: root, current_execution: @owner.admitted_execution,
            execution: active, next_root: root, content_writes: contents.writes,
            authority: @owner.authority)
          @owner.capture(evidence, manifest: manifest, manifest_ref: manifest_ref,
            filtered_input: @owner.filtered_input, config: @owner.command.config)
          @owner.save_entered!
          evidence.apply_in(persistence: @persistence, scope: scope)
        end
        @owner.save_returned!
        [active, manifest, manifest_ref]
      end

      def execution_with_initial_manifest(staged, manifest_ref)
        staged.with(
          status: :active,
          phase: :calling_llm,
          metadata: staged.metadata.merge(
            "base_manifest_ref" => manifest_ref,
            "manifest_ref" => manifest_ref,
            "manifest_refs" => [manifest_ref]
          )
        )
      end

      def admit_execution(raw_message, root:, mode: :invoke, config: {}, preparation_replayable: false)
        begin
          metadata = initial_preparation_metadata(mode.to_sym, preparation_replayable)
        rescue => error
          raise ExecutionRejectedError.from_error(error, agent_id: @agent.agent_id,
            execution_id: config[:phronomy_exact_observers] && config[:phronomy_reserved_execution_id])
        end
        admission = Admission.new(persistence: @persistence, root: root,
          input: raw_message, config: config,
          preparation_metadata: metadata, recovery_owner: @owner)
        participant = config[:phronomy_admission]
        if admission.correlation && !participant
          raise Phronomy::ConfigurationError, "Coordinated admission requires its current owner"
        end
        @owner&.admission_started!(admission, participant)
        participant ? participant.admit(admission) : admission.accept
        @owner&.save_returned!
        admission.result
      end

      def initial_preparation_metadata(mode, replayable)
        {
          "preparation_replayable" => !!replayable,
          IterationBudget::LIMIT_KEY => IterationBudget.validate_limit(@agent.class.max_iterations),
          ExecutionMetadata::CONTRACT_VERSION_KEY => ExecutionMetadata::CONTRACT_VERSION,
          ExecutionMetadata::INVOCATION_MODE_KEY => mode.to_s,
          ExecutionMetadata::PENDING_LLM_ID_KEY => SecureRandom.uuid.to_s.freeze,
          ExecutionMetadata::PENDING_LLM_STARTED_AT_KEY => Time.now.utc.iso8601(6).freeze
        }
      end

      def recovered_config(execution)
        mode = (execution.metadata[ExecutionMetadata::INVOCATION_MODE_KEY] || "invoke").to_sym
        config = {phronomy_recovery_mode: mode}.merge(@agent.__execution_wiring)
        config[:phronomy_output_contract] = OutputContract.restore(execution, @persistence.contents)
        if execution.metadata.key?("durable_context_ref")
          context = @persistence.contents.fetch_json(execution.metadata.fetch("durable_context_ref"))
          unless context.is_a?(Hash)
            raise Phronomy::ExecutionRehydrationRequiredError,
              "execution #{execution.execution_id} has a non-Hash durable_context"
          end
          Phronomy::Values::Immutable.validate_canonical_json!(context, label: "Recovered durable_context")
          config[:durable_context] = Phronomy::Values::Immutable.copy(context)
        end
        config.freeze
      end

      def preparation_failure_result(execution, root, config, error)
        failure = commit_preparation_failure(execution, root, error)
        failure_result(failure.fetch(:execution), failure.fetch(:root),
          failure.fetch(:appended_records), config, failure.fetch(:error))
      end

      def failure_result(execution, root, records, config, error)
        Result.new(execution: execution, root: root, runtime_projection: nil,
          filtered_input: nil, config: config, appended_records: records,
          error: error, admission_outcome: :terminal)
      end

      def commit_preparation_failure(execution, root, error)
        return commit_captured_failure(execution, root, error) if @owner&.capture_supported?
        translated_error = error
        failed = next_root = appended = nil
        @persistence.transaction do |tx|
          error_ref = tx.contents.put_json(Phronomy::Error.diagnostic(translated_error))
          status = ExecutionFailure.status_for(translated_error)
          records = preparation_failure_records(execution, root, status, error_ref)
          appended = tx.journals.append(
            root.agent_id, expected_position: root.journal_position, records: records
          )
          failed = execution.with(
            status: status,
            phase: status,
            working_records: [],
            error_ref: error_ref,
            terminal_reason: translated_error.class.name
          )
          tx.executions.save(
            execution.execution_id, expected_revision: execution.execution_revision, execution: failed
          )
          next_root = root.with(
            agent_revision: root.agent_revision + 1,
            journal_position: root.journal_position + appended.length,
            lifecycle_status: :idle
          )
          tx.agents.save(root.agent_id, expected_revision: root.agent_revision, root: next_root)
        end
        {
          error: translated_error,
          execution: failed,
          root: next_root,
          appended_records: Array(appended).freeze
        }.freeze
      end

      def commit_captured_failure(execution, root, error)
        @owner.begin_stage(:failure)
        contents = InitialPersistenceEvidence::Contents.new(@persistence.contents)
        error_ref = contents.put_json(Phronomy::Error.diagnostic(error))
        status = ExecutionFailure.status_for(error)
        records = preparation_failure_records(execution, root, status, error_ref)
        failed = execution.with(status: status, phase: status, working_records: [],
          error_ref: error_ref, terminal_reason: error.class.name)
        next_root = root.with(agent_revision: root.agent_revision + 1,
          journal_position: root.journal_position + records.length, lifecycle_status: :idle)
        @persistence.coordinator.atomic do |scope|
          evidence = InitialPersistenceEvidence.capture(stage: :failure, persistence: @persistence,
            scope: scope, root: root, current_execution: execution, execution: failed,
            next_root: next_root, appended_records: records, content_writes: contents.writes,
            authority: @owner.authority)
          @owner.capture(evidence, config: @owner.command.config, error: error)
          @owner.save_entered!
          evidence.apply_in(persistence: @persistence, scope: scope)
        end
        @owner.save_returned!
        {execution: failed, root: next_root,
         appended_records: records.each_with_index.map { |record, index| record.with_sequence(root.journal_position + index + 1) }.freeze,
         error: error}.freeze
      end

      def preparation_failure_records(execution, root, status, error_ref)
        records = execution.working_records.map do |record|
          JournalRecord.from_h(record.to_h.merge("context_candidate" => false))
        end
        records << JournalRecord.new(
          agent_id: @agent.agent_id,
          execution_id: execution.execution_id,
          kind: ExecutionFailure.journal_kind_for(status),
          channel: :audit,
          content_ref: error_ref,
          context_generation: root.transcript_generation,
          context_candidate: false
        )
      end

      def assert_local_durable_base!(tx, root)
        tx.assert_agent_watermark!(
          agent_id: root.agent_id,
          agent_revision: root.agent_revision,
          journal_position: root.journal_position
        )
      end
    end
  end
end
