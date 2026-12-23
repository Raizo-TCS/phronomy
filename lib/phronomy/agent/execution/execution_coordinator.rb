# frozen_string_literal: true

require_relative "../../common/managed_object"

require "time"
require "securerandom"

module Phronomy
  module Agent
    class ExecutionCoordinator
      include Phronomy::ManagedObject

      # External/API -> EventLoop control messages.
      StartCommand = Data.define(
        :coordinator, :input, :config, :mode,
        :approval_policy, :approval_listener, :on_event, :result_task,
        :admission_token, :controls
      )
      ResumeCommand = Data.define(
        :coordinator, :execution_id, :approval_request_id,
        :approved, :config, :result_task
      )

      # A resumed approval must never be adopted by the original start handle.
      # Only a hosted decision owns the right to detach its next suspension.
      class ApprovalOperation < OperationResult
        attr_reader :parent_wait, :hosted_context

        def initialize(agent:, name:, parent_wait:, hosted_context: nil)
          super(agent: agent, name: name)
          @parent_wait, @hosted_context = parent_wait, hosted_context
          on_physical_complete do
            @parent_wait = @hosted_context = nil
          end
          on_complete { |_value, _error| @hosted_continuation_task = nil }
        end

        def bind_hosted_continuation(task)
          @hosted_continuation_task = task unless done?
        end

        # The normal hosted handle may follow its still-open observation into
        # the retained continuation. A failed or cancelled observation cannot.
        def hosted_detach_task
          done? ? self : (@hosted_continuation_task || self)
        end
      end

      # The recovery runner uses this task for replay of a framework Tool batch.
      # @api private
      class FrameworkRecoveryTask < Phronomy::AsyncResult
      end

      # Recovery publishes a receipt only after its own coordination commit.
      # The receipt belongs to this incarnation; a new local attempt invalidates it.
      RecoveredCoordinationWait = Data.define(:coordinator, :execution_id, :revision) do
        def current? = coordinator.current_coordination_wait?(self)
      end
      # A local setup failure may transfer to the existing terminal protocol only
      # after it retained an operation or returned an accepted worker handle.
      TerminalCustody = Data.define(:coordinator, :operation, :task, :retained_owner, :error) do
        def accepted? = !retained_owner.nil? || task.is_a?(Phronomy::AsyncResult)
      end
      private_constant :TerminalCustody
      private_constant :ApprovalOperation, :RecoveredCoordinationWait
      attr_reader :recovered_coordination_wait

      def current_coordination_wait?(wait)
        environment = @agent.__execution_environment
        @recovered_coordination_wait.equal?(wait) && environment.ownership.owned?(@agent) &&
          !environment.registry.agent_execution_admitted?(@agent.agent_id)
      end

      # Recovery -> execution-owner commands. These stay on EventLoop and do
      # not carry persistence readers or arbitrary private method names.
      RecoverPreparationCommand = Data.define(
        :coordinator, :execution_id, :expected_execution_revision,
        :result_task, :load_completion
      )
      ContinueRecoveredCommand = Data.define(
        :coordinator, :execution_id, :expected_execution_revision,
        :continuation, :invocation, :runtime_projection, :result_task, :error
      )
      SessionFinishedCommand = Data.define(
        :coordinator, :execution_id, :result_task, :invocation, :error, :fsm_session_id
      )

      # EventLoop -> Offload operation-specific immutable snapshots.
      InitialPreparationCommand = InitialPreparation::Command
      ProviderDispatchPreparationCommand = DispatchPreparation::ProviderCommand
      ToolDispatchPreparationCommand = DispatchPreparation::ToolCommand
      ResumeCommitCommand = ApprovalResumeCommit::Command
      TerminalView = ExecutionOutcomeCommitter::TerminalView
      TerminalCommitCommand = ExecutionOutcomeCommitter::Command
      TerminalDelivery = Data.define(
        :result_task, :application_listener, :approval_listener,
        :handoff_request, :handoff_manifest
      )

      # Offload -> EventLoop operation results. No live Agent/Invocation object is
      # mutated by a worker; these values are validated and applied on EventLoop.
      InitialPreparationResult = InitialPreparation::Result
      ProviderDispatchPreparationResult = DispatchPreparation::ProviderResult
      ToolDispatchPreparationResult = DispatchPreparation::ToolResult
      ResumeCommitResult = ApprovalResumeCommit::Result
      TerminalOutcome = ExecutionOutcomeCommitter::Outcome

      InitialPreparationRecoveryReady = Data.define(
        :coordinator, :execution_id, :expected_execution_revision,
        :result_task, :load_completion, :result, :error
      )
      ProviderDispatchPreparationReady = Data.define(
        :coordinator, :operation, :result, :error
      )
      ToolDispatchPreparationReady = Data.define(
        :coordinator, :operation, :result, :error
      )
      ResumeCommitReady = Data.define(
        :coordinator, :request, :operation, :result, :error
      )
      TerminalCommitReady = Data.define(
        :coordinator, :operation, :delivery, :outcome, :error
      )
      DetachHostedWait = Data.define(:coordinator, :wait, :task, :parent, :completion)
      private_constant :DetachHostedWait
      SuspensionCancelledCommand = Data.define(:coordinator, :execution_id)

      DeferredTerminalCommand = Data.define(
        :coordinator, :execution_id, :result_task, :invocation,
        :source_error, :fsm_session_id
      )

      def initialize(agent)
        @agent = agent
        @initial_preparation = InitialPreparation.new(agent: agent, persistence: agent.persistence)
        @dispatch_preparation = DispatchPreparation.new(agent: agent, persistence: agent.persistence)
        @approval_resume_commit = ApprovalResumeCommit.new(agent_id: agent.agent_id, persistence: agent.persistence)
        @outcome_committer = build_outcome_committer
      end

      def start(
        input, config: {}, mode: :invoke,
        approval_policy: nil, approval_listener: nil, on_event: nil
      )
        @agent.send(:__assert_live_agent!)
        @agent.send(:_reject_removed_generic_identity_keys!, config)
        result_task = OperationResult.new(agent: @agent, name: "agent-#{@agent.agent_id}-#{mode}")
        controls = Phronomy::InvocationControls.new(
          context: config[:invocation_context],
          cancellation_token: config[:cancellation_token]
        )
        controls.bind(result_task, track_completion: false)
        config = config.merge(cancellation_token: controls.token,
          phronomy_reserved_execution_id: config[:phronomy_reserved_execution_id] || SecureRandom.uuid.freeze)
        command = StartCommand.new(
          coordinator: self,
          input: input,
          config: @agent.__invocation_config(config).dup.freeze,
          mode: mode.to_sym,
          approval_policy: approval_policy,
          approval_listener: approval_listener,
          on_event: on_event,
          result_task: result_task,
          admission_token: Object.new.freeze,
          controls: controls
        )
        unless post_control(@agent.__execution_environment, command)
          controls.close
          fail_task(result_task, runtime_rejected_error(:start))
        end
        result_task
      rescue => error
        controls&.close
        fail_task(result_task, error) if defined?(result_task) && result_task
        result_task
      end

      def resume(
        execution_id,
        approval_request_id:,
        approved:,
        config: {}, parent_wait: nil, hosted_context: nil
      )
        @agent.send(:__assert_live_agent!)
        @agent.send(:_reject_removed_generic_identity_keys!, config)
        result_task = ApprovalOperation.new(agent: @agent, parent_wait: parent_wait, hosted_context: hosted_context,
          name: "agent-approval-resume:#{execution_id}")
        command = ResumeCommand.new(
          coordinator: self,
          execution_id: execution_id.to_s.freeze,
          approval_request_id: approval_request_id.to_s.freeze,
          approved: !!approved,
          config: config.dup.freeze,
          result_task: result_task
        )
        unless post_control(@agent.__execution_environment, command)
          fail_task(result_task, runtime_rejected_error(:resume))
        end
        result_task
      rescue => error
        fail_task(result_task, error) if defined?(result_task) && result_task
        result_task
      end

      # Submit the committed wait for final ownership checks on the EventLoop.
      # @api private
      def request_hosted_detach(wait, task:, parent:)
        completion = Phronomy::AsyncResult.deferred(name: "detach-hosted-approval")
        command = DetachHostedWait.new(coordinator: self, wait: wait, task: task, parent: parent, completion: completion)
        accepted = @agent.__execution_environment.receiver.post(command, completion: completion)
        raise Phronomy::RuntimeShutdownError, "EventLoop rejected hosted detach" unless accepted
        completion
      end

      # Called only from an Agent FSMSession external-operation dispatch state on
      # EventLoop. Each method captures one operation-specific immutable snapshot
      # and sends only that snapshot to OffloadPool.
      # @api private
      def prepare_provider_dispatch(invocation, event_sink:, streaming:)
        complete_prior_dispatch_continuation(invocation, event_sink)
        state = dispatch_preparation_state!(
          invocation, event_sink, phase: :calling_llm, kind: "Provider"
        )
        operation = capture_provider_preparation(
          state, invocation, fsm_session_id: event_sink.fsm_session_id, streaming: streaming
        )
        submit_provider_dispatch_preparation(operation)
        nil
      rescue => error
        event_sink.post(:llm_setup_failed, error)
        nil
      end

      # @api private
      def prepare_tool_dispatch(invocation, event_sink:)
        complete_prior_dispatch_continuation(invocation, event_sink)
        state = dispatch_preparation_state!(
          invocation, event_sink, phase: :dispatching_tools, kind: "Tool"
        )
        operation = capture_tool_preparation(
          state, invocation, fsm_session_id: event_sink.fsm_session_id
        )
        submit_tool_dispatch_preparation(operation)
        nil
      rescue => error
        event_sink.post(:tool_setup_failed, error)
        nil
      end

      def submit_provider_dispatch_preparation(operation)
        environment = @agent.__execution_environment
        return retain_dispatch_preparation(operation, :provider) if retained_dispatch_eligible?(operation)

        task = environment.submit(admission: :immediate) do
          @dispatch_preparation.prepare_provider(operation)
        end
        task.on_complete do |result, error|
          ready = ProviderDispatchPreparationReady.new(
            coordinator: self,
            operation: operation,
            result: result,
            error: error
          )
          unless post_control(environment, ready)
            Phronomy::RuntimeSettings.current.logger&.warn(
              "[Phronomy] EventLoop rejected Provider dispatch preparation result for " \
              "#{operation.execution_id}"
            )
          end
        end
      end

      def submit_tool_dispatch_preparation(operation)
        environment = @agent.__execution_environment
        return retain_dispatch_preparation(operation, :tool) if retained_dispatch_eligible?(operation)

        task = environment.submit(admission: :immediate) do
          @dispatch_preparation.prepare_tools(operation)
        end
        task.on_complete do |result, error|
          ready = ToolDispatchPreparationReady.new(
            coordinator: self,
            operation: operation,
            result: result,
            error: error
          )
          unless post_control(environment, ready)
            Phronomy::RuntimeSettings.current.logger&.warn(
              "[Phronomy] EventLoop rejected Tool dispatch preparation result for " \
              "#{operation.execution_id}"
            )
          end
        end
      end

      # Every control message is delivered by EventLoop. This method is the only
      # coordinator entry point allowed to advance Phronomy-managed live state.
      # @api private
      def deliver_on_event_loop(command)
        environment = @agent.__execution_environment
        assert_event_loop!(environment)

        case command
        when StartCommand
          begin_start_on_event_loop(command)
        when RecoverPreparationCommand
          recover_preparation_on_event_loop(command)
        when ContinueRecoveredCommand
          continue_recovered_on_event_loop(command)
        when SessionFinishedCommand
          finish_on_event_loop(command.execution_id, command.result_task,
            command.invocation, command.error, fsm_session_id: command.fsm_session_id)
        when InitialPreparationRecoveryReady
          apply_initial_preparation_recovery_on_event_loop(command)
        when ProviderDispatchPreparationReady
          apply_provider_dispatch_preparation_on_event_loop(command)
        when ToolDispatchPreparationReady
          apply_tool_dispatch_preparation_on_event_loop(command)
        when DetachHostedWait
          detach_hosted_wait(command, environment)
        when ResumeCommand
          begin_resume_on_event_loop(command)
        when ResumeCommitReady
          apply_resume_commit_on_event_loop(command)
        when TerminalCommitReady
          environment.publish_save(command.operation, command.error) do |delivery_error|
            if delivery_error
              environment.registry.agent_completion_waiters(command.operation.execution_id).each do |observer|
                observer.fail(delivery_error)
              end
            else
              apply_terminal_commit_on_event_loop(command)
            end
          end
        when DeferredTerminalCommand
          resume_deferred_terminal_on_event_loop(command)
        when ExecutionCancellation::Command
          environment.registry.terminal_operation(command.execution_id)&.request_wait_cancellation
          cancel_suspended_on_event_loop(command.execution_id)
        when SuspensionCancelledCommand
          cancel_suspended_on_event_loop(command.execution_id)
        else
          raise Phronomy::Error, "unknown Agent control command: #{command.class}"
        end
      end

      private

      # Called on EventLoop after the host has read the committed wait outside it.
      def detach_hosted_wait(command, environment)
        wait = command.wait
        registry = environment.registry
        state = registry.agent_execution_state(wait.execution_id)
        binding = @suspended_cancellation
        source_task = command.task || binding&.fetch(2)
        task = source_task.is_a?(ApprovalOperation) ? source_task.hosted_detach_task : source_task
        parent = command.parent
        if task.is_a?(ApprovalOperation) && (!command.task || !task.parent_wait&.current?)
          raise Phronomy::AgentBusyError, "This handle does not own the resumed child wait"
        end
        if parent && registry.agent_execution_admitted?(parent.agent_id)
          raise Phronomy::AgentBusyError, "Hosted parent has another local execution"
        end
        unless state && state.agent.equal?(@agent) && state.execution.status == :suspended &&
            state.execution.execution_revision == wait.execution_revision && state.fsm_session_id.nil? &&
            state.execution.approval_request&.fetch("id", nil) == wait.approval_request_id &&
            binding && task.is_a?(OperationResult) && binding[1].equal?(state.invocation) && binding[2].equal?(task) &&
            !state.invocation.config[:cancellation_token]&.cancelled? && registry.agent_execution_quiescent?(wait.execution_id)
          raise Phronomy::AgentBusyError, "Hosted operation no longer owns this approval wait"
        end
        registry.mark_agent_execution_admission(@agent.agent_id, execution_id: wait.execution_id,
          state: :suspended, expected_state: :suspended)
        task.reserve_approval_detach!(command, parent: parent)
        begin
          # release_agent_execution validates all remaining physical work before mutation.
          registry.release_agent_execution(wait.execution_id)
        rescue
          environment.ownership.finish_unload(@agent, command, success: false, parent: parent)
          raise
        end
        clear_suspended_cancellation
        registry.release_agent_execution_admission(@agent.agent_id, execution_id: wait.execution_id)
        waiters = registry.take_agent_completion_waiters(wait.execution_id, fallback: task)
        environment.ownership.finish_unload(@agent, command, success: true, parent: parent)
        waiters.each { |waiter| @agent.send(:_complete_result_task, waiter, wait) }
        command.completion.complete(wait)
      rescue => error
        command.completion.fail(error)
      end

      # ----------------------------------------------------------------------
      # Initial preparation
      # ----------------------------------------------------------------------

      def begin_start_on_event_loop(request)
        environment = @agent.__execution_environment
        request.controls.check_start!
        root = @agent.send(:__root_for_operation)
        if root.lifecycle_status == :closed
          request.controls.close
          deliver_start_failure_on_event_loop(
            request,
            Phronomy::Error.new("agent is closed: #{@agent.agent_id}")
          )
          return
        end

        @agent.send(:__assert_live_agent!)
        admitted = false
        environment.registry.admit_agent_execution(
          @agent.agent_id,
          owner_token: request.admission_token
        )
        admitted = true

        # Ownership purge may begin on an application thread between the first
        # live-owner check and EventLoop admission. Re-check after the slot is
        # installed: once this check succeeds, purge observes the admission and
        # must abort instead of deleting the Agent underneath this start.
        @agent.send(:__assert_live_agent!)

        @recovered_coordination_wait = nil
        operation = capture_initial_preparation(request, root)
        owner = InitialPreparationRecoveryOperation.new(agent: @agent, coordinator: self,
          environment: environment, command: operation, request: request)
        owner.start
      rescue => error
        if owner && environment.registry.owns_initial_preparation?(owner)
          owner.shutdown(error)
        else
          if admitted
            environment.registry.release_agent_execution_admission(@agent.agent_id,
              owner_token: request.admission_token)
          end
          request.controls.close
          deliver_start_failure_on_event_loop(request, error)
        end
      end

      def apply_retained_initial_preparation_on_event_loop(owner, result)
        environment = @agent.__execution_environment
        assert_event_loop!(environment)
        unless environment.registry.owns_initial_preparation?(owner)
          raise Phronomy::Error, "Initial preparation no longer owns its admission"
        end
        @agent.send(:__assert_live_agent!)
        request = (result.admission_outcome == :active) ? owner.application_request : owner.request
        if result.admission_outcome == :active
          owner.controls.check_start!
          owner.controls.token&.raise_if_cancelled!
        end
        environment.registry.bind_initial_preparation(owner)
        apply_initial_live_state(result)
        if result.admission_outcome == :terminal
          discard_unadmitted_initial_projection(owner, environment)
          callback_error = unless request.result_task.done?
            @agent.send(:_deliver_stream_event, request.on_event,
              StreamEvent.new(type: terminal_event_type(result.error), payload: {error: result.error}))
          end
          settle_execution_waiters(environment, result.execution.execution_id,
            request.result_task, callback_error, terminal_event_type(result.error), nil, result.error)
        else
          register_initial_session_on_event_loop(request, result, owner: owner)
        end
      end

      def discard_unadmitted_initial_projection(owner, environment)
        state = environment.registry.agent_execution_state(owner.execution_id)
        return unless state
        session = owner.initial_session
        known_unadmitted = session && (!owner.session_registration_attempted ||
          (environment.respond_to?(:session_admitted?) && !environment.session_admitted?(session.id)))
        unless known_unadmitted && environment.registry.discard_initial_projection(owner)
          raise Phronomy::Error, "Initial terminal cleanup cannot discard an admitted or unknown session"
        end
      end

      # Local application can lose its response too. Reuse the same saved
      # journal identities instead of appending a terminal audit twice.
      def apply_initial_live_state(result)
        existing = @agent.send(:_journal_records_snapshot).to_h { |record| [record.record_id, record] }
        missing = result.appended_records.reject do |record|
          prior = existing[record.record_id]
          if prior && prior.to_h != record.to_h
            raise Phronomy::Error, "Initial journal application conflicts with its captured record"
          end
          prior
        end
        apply_agent_live_state(root: result.root, appended_records: missing)
      end

      def capture_initial_preparation(request, root)
        InitialPreparationCommand.new(
          root: root,
          journal_records: @agent.send(:_journal_records_snapshot),
          input: request.input,
          config: request.config,
          preparation_replayable: initial_preparation_replayable?(
            request.input,
            request.config,
            request.approval_policy
          )
        )
      end

      def initial_preparation_replayable?(input, config, approval_policy)
        return false unless input.is_a?(String)
        return false unless approval_policy.nil?
        if config.key?(:phronomy_control_bindings) ||
            config.key?(:phronomy_transfer_context)
          return false unless config[:phronomy_execution_participant]
        end

        invocation_context = config[:invocation_context]
        return true unless invocation_context

        %i[approval_policy redaction_policy token_budget].none? do |name|
          invocation_context.respond_to?(name) &&
            !invocation_context.public_send(name).nil?
        end
      end

      def build_initial_session(request, prepared, environment)
        Phronomy::Tracing::Automatic.observe_task(
          request.result_task,
          "agent.execution",
          usage: ->(value) { value.is_a?(Hash) ? value[:usage]&.to_h&.freeze : nil },
          input: request.input,
          agent_id: @agent.agent_id,
          execution_id: prepared.execution.execution_id,
          mode: request.mode,
          **@agent.send(:_build_caller_meta, prepared.config)
        )
        effective_config = prepared.config.merge(
          phronomy_execution_coordinator: self,
          phronomy_runtime_projection: prepared.runtime_projection,
          phronomy_filtered_input: prepared.filtered_input,
          execution_id: prepared.execution.execution_id
        )
        invocation = Agent::AgentInvocation.new(
          agent: @agent,
          input: prepared.filtered_input,
          config: effective_config,
          approval_policy: request.approval_policy,
          approval_listener: request.approval_listener,
          mode: request.mode,
          event_listener: request.on_event
        )
        environment.build_agent_session(persist_outcome: true, invocation: invocation)
      end

      def register_initial_session_on_event_loop(request, prepared, owner: nil)
        environment = @agent.__execution_environment
        setup_step = :build
        session = owner&.initial_session || build_initial_session(request, prepared, environment)
        owner.initial_session = session if owner
        setup_step = :install
        state = environment.registry.agent_execution_state(prepared.execution.execution_id)
        if state
          unless owner && state.agent.equal?(@agent) && state.coordinator.equal?(self) &&
              state.fsm_session_id == session.id && state.invocation.equal?(session.context)
            raise Phronomy::Error, "Agent execution #{prepared.execution.execution_id.inspect} is already live"
          end
        else
          environment.registry.install_agent_execution(
            execution_id: prepared.execution.execution_id,
            agent: @agent,
            coordinator: self,
            execution: prepared.execution,
            runtime_projection: prepared.runtime_projection,
            base_manifest: prepared.runtime_projection.manifest,
            invocation: session.context,
            fsm_session_id: session.id
          )
        end
        setup_step = :waiter
        environment.registry.register_agent_completion_waiter(
          prepared.execution.execution_id,
          request.result_task
        )
        return if owner && environment.respond_to?(:session_admitted?) && environment.session_admitted?(session.id)
        if owner&.session_registration_attempted && !environment.respond_to?(:session_admitted?)
          raise Phronomy::Error, "Initial session registration has no authoritative admission observation"
        end
        owner.session_registration_attempted = true if owner
        setup_step = :register
        begin
          execution_session_runner(environment).register(session, request.result_task)
        rescue
          # A lost registration response cannot authorize another session.
          # The same EventLoop can positively confirm this exact admission.
          raise unless owner && environment.respond_to?(:session_admitted?) && environment.session_admitted?(session.id)
        end
      rescue => error
        raise unless owner&.original_delivery? && initial_setup_rejected?(owner, environment, setup_step)
        owner.handover_setup_failure(prepared, error)
      end

      def initial_setup_rejected?(owner, environment, step)
        case step
        when :build
          !owner.initial_session && !owner.session_registration_attempted
        when :install
          state = environment.registry.agent_execution_state(owner.execution_id)
          !state || !state.agent.equal?(@agent) || !state.coordinator.equal?(self)
        when :register
          environment.respond_to?(:session_admitted?) && !environment.session_admitted?(owner.initial_session.id)
        else
          false
        end
      end

      def deliver_start_failure_on_event_loop(request, error)
        callback_error = @agent.send(
          :_deliver_stream_event,
          request.on_event,
          StreamEvent.new(
            type: terminal_event_type(error),
            payload: {error: error}
          )
        )
        settle_after_terminal(
          request.result_task,
          callback_error,
          terminal_event_type(error),
          nil,
          error
        )
      end

      # Restarts only the replay-safe initial preparation region of an already
      # durably admitted logical Execution. Runtime-only caller state is not
      # reconstructed here; the durable preparation inputs are authoritative.
      # @api private
      def start_initial_preparation_recovery_on_event_loop(
        execution,
        result_task,
        load_completion:
      )
        environment = @agent.__execution_environment
        assert_event_loop!(environment)
        state = environment.registry.agent_execution_state(execution.execution_id)
        unless state && state.agent.equal?(@agent) &&
            state.execution.execution_revision == execution.execution_revision &&
            state.execution.status == :preparing &&
            state.execution.phase.to_sym == :preparing
          error = Phronomy::ExecutionRehydrationRequiredError.new(
            "stale :preparing Recovery installation for #{execution.execution_id}"
          )
          fail_task(result_task, error)
          load_completion.fail(error)
          return
        end

        operation = InitialPreparation::RecoveryCommand.new(
          execution: execution,
          root: @agent.send(:__root_for_operation),
          journal_records: @agent.send(:_journal_records_snapshot)
        )
        task = environment.submit(admission: :immediate) do
          @initial_preparation.recover(operation)
        end
        task.on_complete do |result, error|
          ready = InitialPreparationRecoveryReady.new(
            coordinator: self,
            execution_id: execution.execution_id.to_s.freeze,
            expected_execution_revision: execution.execution_revision,
            result_task: result_task,
            load_completion: load_completion,
            result: result,
            error: error
          )
          unless post_control(environment, ready)
            rejected = runtime_rejected_error(:initial_preparation_recovery)
            fail_task(result_task, rejected)
            load_completion.fail(rejected)
          end
        end
      rescue => error
        # simplecov:disable
        begin
          if defined?(environment) && environment.executing?
            release_initial_preparation_recovery_runtime_state(
              environment,
              execution.execution_id
            )
          end
        rescue
          nil
        end
        translated_error = error
        fail_task(result_task, translated_error)
        load_completion.fail(translated_error)
        # simplecov:enable
      end

      def apply_initial_preparation_recovery_on_event_loop(ready)
        environment = @agent.__execution_environment
        state = environment.registry.agent_execution_state(ready.execution_id)
        unless state && state.agent.equal?(@agent) &&
            state.execution.execution_revision == ready.expected_execution_revision &&
            state.execution.status == :preparing &&
            state.execution.phase.to_sym == :preparing
          error = Phronomy::ExecutionRehydrationRequiredError.new(
            "stale initial preparation Recovery result for #{ready.execution_id}"
          )
          fail_task(ready.result_task, error)
          ready.load_completion.fail(error)
          return
        end

        if ready.error
          release_initial_preparation_recovery_runtime_state(
            environment,
            ready.execution_id
          )
          error = ready.error
          fail_task(ready.result_task, error)
          ready.load_completion.fail(error)
          return
        end

        result = ready.result
        case result.admission_outcome
        when :terminal
          settle_failed_preparation_recovery_on_event_loop(ready, environment)
          ready.load_completion.complete(@agent)
        when :active
          restart_prepared_execution_on_event_loop(ready, environment)
          ready.load_completion.complete(@agent)
        else
          error = Phronomy::ExecutionRehydrationRequiredError.new(
            "unexpected initial preparation Recovery outcome: #{result.admission_outcome.inspect}"
          )
          release_initial_preparation_recovery_runtime_state(
            environment,
            ready.execution_id
          )
          fail_task(ready.result_task, error)
          ready.load_completion.fail(error)
        end
      rescue => error
        # simplecov:disable
        begin
          release_initial_preparation_recovery_runtime_state(
            environment,
            ready.execution_id
          )
        rescue
          nil
        end
        translated_error = error
        fail_task(ready.result_task, translated_error)
        ready.load_completion.fail(translated_error)
        # simplecov:enable
      end

      def settle_failed_preparation_recovery_on_event_loop(ready, environment)
        result = ready.result
        apply_agent_live_state(
          root: result.root,
          appended_records: result.appended_records
        )
        environment.registry.replace_agent_execution(
          ready.execution_id,
          execution: result.execution
        )
        environment.registry.release_agent_execution(ready.execution_id)
        environment.registry.release_agent_execution_admission(
          @agent.agent_id,
          execution_id: ready.execution_id
        )
        event_type = terminal_event_type(result.error)
        callback_error = deliver_terminal(
          @agent.send(:_phronomy_event_listener),
          event_type,
          error: result.error
        )
        settle_after_terminal(
          ready.result_task,
          callback_error,
          event_type,
          nil,
          result.error
        )
      end

      def restart_prepared_execution_on_event_loop(ready, environment)
        result = ready.result
        apply_agent_live_state(
          root: result.root,
          appended_records: result.appended_records
        )
        admission_token = environment.registry.agent_execution_admission_token(ready.execution_id,
          agent: @agent, coordinator: self)
        environment.registry.release_agent_execution(ready.execution_id)
        mode = (
          result.execution.metadata[ExecutionMetadata::INVOCATION_MODE_KEY] ||
            "invoke"
        ).to_sym
        request = StartCommand.new(
          coordinator: self,
          input: result.filtered_input,
          config: result.config,
          mode: mode,
          approval_policy: nil,
          approval_listener: nil,
          on_event: @agent.send(:_phronomy_event_listener),
          result_task: ready.result_task,
          admission_token: admission_token,
          controls: nil
        )
        begin
          register_initial_session_on_event_loop(request, result)
        rescue => error
          begin_terminal_after_start_failure_on_event_loop(
            request: request,
            prepared: result,
            error: error
          )
        end
      end

      def release_initial_preparation_recovery_runtime_state(
        environment,
        execution_id
      )
        state = environment.registry.agent_execution_state(execution_id)
        environment.registry.release_agent_execution(execution_id) if state
        environment.registry.release_agent_execution_admission(
          @agent.agent_id,
          execution_id: execution_id
        )
      end

      # ----------------------------------------------------------------------
      # External-operation causal durable barriers
      # ----------------------------------------------------------------------

      def dispatch_preparation_state!(invocation, event_sink, phase:, kind:)
        environment = @agent.__execution_environment
        assert_event_loop!(environment)
        state = environment.registry.agent_execution_state(invocation.execution_id)
        validate_live_session!(state, invocation, event_sink.fsm_session_id)
        unless environment.session_phase(event_sink.fsm_session_id) == phase
          raise Phronomy::Error,
            "#{kind} dispatch preparation requires the owning FSMSession to be in #{phase.inspect}"
        end
        state
      end

      def capture_provider_preparation(state, invocation, fsm_session_id:, streaming:)
        ProviderDispatchPreparationCommand.new(
          execution_id: state.execution_id,
          fsm_session_id: fsm_session_id.to_s.freeze,
          expected_execution_revision: state.execution.execution_revision,
          root: @agent.send(:__root_for_operation),
          journal_records: @agent.send(:_journal_records_snapshot),
          execution: state.execution,
          base_manifest: state.base_manifest,
          invocation_config: invocation.config.dup.freeze,
          runtime_snapshot: invocation.runtime_snapshot,
          streaming: !!streaming,
          pending_llm_call_id: SecureRandom.uuid.to_s.freeze,
          pending_llm_started_at: Time.now.utc.iso8601(6).freeze
        )
      end

      def capture_tool_preparation(state, invocation, fsm_session_id:)
        tool_batch_snapshot = ExecutionMetadata.build_tool_batch_snapshot(invocation)
        if tool_batch_snapshot.empty?
          raise Phronomy::Error, "Tool dispatch preparation requires a non-empty Tool batch"
        end

        ToolDispatchPreparationCommand.new(
          execution_id: state.execution_id,
          fsm_session_id: fsm_session_id.to_s.freeze,
          expected_execution_revision: state.execution.execution_revision,
          root: @agent.send(:__root_for_operation),
          execution: state.execution,
          runtime_snapshot: invocation.runtime_snapshot,
          tool_batch_snapshot: tool_batch_snapshot,
          invocation_config: invocation.config.dup.freeze
        )
      end

      def apply_provider_dispatch_preparation_on_event_loop(ready)
        operation = ready.operation
        state = authoritative_state_for_operation(
          execution_id: operation.execution_id,
          fsm_session_id: operation.fsm_session_id,
          expected_execution_revision: operation.expected_execution_revision,
          expected_fsm_state: :calling_llm
        )
        return unless state

        if ready.error
          if ready.error.is_a?(Phronomy::ExecutionRehydrationRequiredError)
            mark_barrier_recovery_required(operation, ready.error)
          else
            state.invocation.event_sink.post(:llm_setup_failed, ready.error)
          end
          return
        end

        apply_confirmed_provider_dispatch_preparation_on_event_loop(
          operation,
          ready.result,
          state
        )
      rescue => error
        state&.invocation&.event_sink&.post(:llm_setup_failed, error)
      end

      def apply_tool_dispatch_preparation_on_event_loop(ready)
        operation = ready.operation
        state = authoritative_state_for_operation(
          execution_id: operation.execution_id,
          fsm_session_id: operation.fsm_session_id,
          expected_execution_revision: operation.expected_execution_revision,
          expected_fsm_state: :dispatching_tools
        )
        return unless state

        if ready.error
          if ready.error.is_a?(Phronomy::ExecutionRehydrationRequiredError)
            mark_barrier_recovery_required(operation, ready.error)
          else
            state.invocation.event_sink.post(:tool_setup_failed, ready.error)
          end
          return
        end

        apply_confirmed_tool_dispatch_preparation_on_event_loop(
          operation,
          ready.result,
          state
        )
      rescue => error
        state&.invocation&.event_sink&.post(:tool_setup_failed, error)
      end

      def apply_confirmed_provider_dispatch_preparation_on_event_loop(
        operation,
        result,
        state
      )
        environment = @agent.__execution_environment
        if result.runtime_projection
          environment.registry.replace_agent_execution(
            operation.execution_id,
            execution: result.execution,
            runtime_projection: result.runtime_projection
          )
        else
          environment.registry.replace_agent_execution(
            operation.execution_id,
            execution: result.execution
          )
        end
        state.invocation.acknowledge_runtime_snapshot(operation.runtime_snapshot)

        if result.error
          state.invocation.event_sink.post(:llm_setup_failed, result.error)
          return
        end

        dispatch_prepared_provider_on_event_loop(operation, result, state)
      end

      def dispatch_prepared_provider_on_event_loop(operation, result, state, event_sink: state.invocation.event_sink)
        Agent::InvocationActions.start_prepared_provider_call(
          agent: @agent,
          environment: @agent.__execution_environment,
          event_sink: event_sink,
          invocation: state.invocation,
          projection: result.runtime_projection,
          streaming: operation.streaming
        )
      end

      def apply_confirmed_tool_dispatch_preparation_on_event_loop(
        operation,
        result,
        state
      )
        environment = @agent.__execution_environment
        environment.registry.replace_agent_execution(
          operation.execution_id,
          execution: result.execution
        )
        state.invocation.acknowledge_runtime_snapshot(operation.runtime_snapshot)
        dispatch_prepared_tools_on_event_loop(state)
      end

      def dispatch_prepared_tools_on_event_loop(state, event_sink: state.invocation.event_sink)
        Agent::InvocationActions.start_prepared_tool_dispatch(
          environment: @agent.__execution_environment,
          event_sink: event_sink,
          invocation: state.invocation
        )
      end

      def mark_barrier_recovery_required(operation, error)
        environment = @agent.__execution_environment
        environment.registry.mark_agent_execution_admission(
          @agent.agent_id,
          execution_id: operation.execution_id,
          state: :recovery_required
        )
        Phronomy::RuntimeSettings.current.logger&.warn(
          "[Phronomy] causal durable barrier requires recovery for " \
          "#{operation.execution_id}: #{error.class}: #{error.message}"
        )
      end

      def retained_dispatch_eligible?(command)
        command.invocation_config[:phronomy_execution_participant] || !command.execution.metadata["execution_extension"]
      end

      def retain_dispatch_preparation(command, kind)
        environment = @agent.__execution_environment
        state = environment.registry.agent_execution_state(command.execution_id)
        DispatchRecoveryOperation.new(agent: @agent, coordinator: self, environment: environment,
          command: command, invocation: state.invocation, dispatch_kind: kind,
          original_waiters: environment.registry.agent_completion_waiters(command.execution_id),
          preparer: @dispatch_preparation).start
      end

      # Reaching a later dispatch entry through the same FSM proves its previous
      # continuation progressed, even if that handoff's local reply was lost.
      def complete_prior_dispatch_continuation(invocation, event_sink)
        owner = @agent.__execution_environment.registry.dispatch_operation(invocation.execution_id)
        return unless owner && owner.invocation.equal?(invocation) &&
          owner.fsm_session_id.to_s == event_sink.fsm_session_id.to_s && owner.continuation_authorized?
        owner.continuation_completed!
        owner.retire_after_delivery
      end

      def dispatch_recovery_failed_on_event_loop(owner, _failure)
        assert_event_loop!(owner.environment)
        return unless owner.environment.registry.owns_dispatch_operation?(owner)
        owner.environment.registry.mark_agent_execution_admission(@agent.agent_id,
          execution_id: owner.execution_id, state: :recovery_required)
        # The original stream observation is closed. The recovery receipt exposes
        # a fresh execution observation rather than reviving its old callbacks.
        owner.invocation.event_listener = nil
      end

      def stop_retained_dispatch_on_event_loop(owner, error)
        environment = owner.environment
        registry = environment.registry
        assert_event_loop!(environment)
        state = retained_dispatch_state!(owner)
        dispatch_recovery_failed_on_event_loop(owner, nil) if owner.pending?
        unless state.execution.to_h == owner.command.execution.to_h &&
            @agent.send(:__root_for_operation).to_h == owner.command.root.to_h
          raise Phronomy::Persistence::StateConflictError, "Live state changed before preparation failure handoff"
        end
        owner.prepare_failed_continuation!
        owner.application_applied!
        owner.prepare_continuation
        registry.register_agent_completion_waiter(owner.execution_id, owner.continuation_task)
        delivery = owner.prepare_continuation_delivery
        if owner.continuation_authorized?
          unless owner.continuation_returned? && delivery.retry_rejected! && delivery.finish_handoff?
            raise runtime_rejected_error(:dispatch_preparation_failure)
          end
        else
          owner.authorize_continuation!
          event = (owner.dispatch_kind == :provider) ? :llm_setup_failed : :tool_setup_failed
          delivery.post(event, error)
          owner.continuation_returned!
          raise runtime_rejected_error(:dispatch_preparation_failure) unless delivery.finish_handoff?
        end
        registry.mark_agent_execution_admission(@agent.agent_id,
          execution_id: owner.execution_id, state: :executing)
        owner.continuation_completed!(:stopped)
      end

      def retained_dispatch_state!(owner)
        registry = owner.environment.registry
        state = registry.agent_execution_state(owner.execution_id)
        unless registry.owns_dispatch_operation?(owner) && state.invocation.equal?(owner.invocation) &&
            state.fsm_session_id.to_s == owner.command.fsm_session_id.to_s
          raise Phronomy::Error, "Original dispatch preparation owner changed"
        end
        state
      end

      def apply_retained_dispatch_on_event_loop(owner, outcome)
        environment = owner.environment
        registry = environment.registry
        assert_event_loop!(environment)
        state = retained_dispatch_state!(owner)
        dispatch_recovery_failed_on_event_loop(owner, nil) if owner.pending?
        command = owner.command
        if owner.continuation_authorized?
          unless state.execution.to_h == outcome.execution.to_h &&
              @agent.send(:__root_for_operation).to_h == command.root.to_h
            raise Phronomy::Persistence::StateConflictError, "Applied dispatch state changed before notification repair"
          end
          delivery = owner.continuation_delivery
          if owner.continuation_returned? && delivery&.retry_rejected! && delivery.finish_handoff?
            registry.mark_agent_execution_admission(@agent.agent_id,
              execution_id: owner.execution_id, state: :executing)
            owner.continuation_completed!
            return
          end
          raise Phronomy::ExecutionRehydrationRequiredError, "Dispatch continuation already authorized; it cannot be replayed"
        end
        phase = (owner.dispatch_kind == :provider) ? :calling_llm : :dispatching_tools
        unless environment.session_phase(command.fsm_session_id) == phase &&
            [command.execution.to_h, outcome.execution.to_h].include?(state.execution.to_h) &&
            @agent.send(:__root_for_operation).to_h == command.root.to_h
          raise Phronomy::Persistence::StateConflictError, "Original live dispatch pre/post state changed"
        end
        unless owner.applied?
          projection = outcome.respond_to?(:runtime_projection) && outcome.runtime_projection
          if projection
            registry.replace_agent_execution(owner.execution_id,
              execution: outcome.execution, runtime_projection: projection)
          else
            registry.replace_agent_execution(owner.execution_id, execution: outcome.execution)
          end
          state.invocation.acknowledge_runtime_snapshot(command.runtime_snapshot)
          owner.application_applied!
        end
        registry.mark_agent_execution_admission(@agent.agent_id,
          execution_id: owner.execution_id, state: :executing)
        owner.prepare_continuation
        registry.register_agent_completion_waiter(owner.execution_id, owner.continuation_task)
        delivery = owner.prepare_continuation_delivery
        error = outcome.respond_to?(:error) && outcome.error
        begin
          if owner.captured_cancellation_requested?
            raise Phronomy::CancellationError, "Agent execution cancellation was recorded before dispatch"
          end
          @agent.send(:check_cancellation!, state.invocation.config, "invocation cancelled before recovered dispatch")
        rescue Phronomy::CancellationError, Phronomy::TimeoutError => cancellation
          error = cancellation
        end
        # The local notification bridge can resend a positively rejected event,
        # but never restores the external dispatch authorization.
        return unless owner.authorize_continuation!
        if error
          event = (owner.dispatch_kind == :provider) ? :llm_setup_failed : :tool_setup_failed
          delivery.post(event, error)
        else
          # Authorization precedes the external admission edge. A raised call
          # does not prove rejection and cannot authorize business replay.
          if owner.dispatch_kind == :provider
            dispatch_prepared_provider_on_event_loop(command, outcome, state, event_sink: delivery)
          else
            dispatch_prepared_tools_on_event_loop(state, event_sink: delivery)
          end
        end
        owner.continuation_returned!
        raise runtime_rejected_error(:dispatch_continuation) unless delivery.finish_handoff?
        owner.continuation_completed!
      end

      # ----------------------------------------------------------------------
      # Approval resume
      # ----------------------------------------------------------------------

      def begin_resume_on_event_loop(request)
        environment = @agent.__execution_environment
        state = environment.registry.agent_execution_state(request.execution_id)
        unless state
          fail_task(
            request.result_task,
            Phronomy::ExecutionRehydrationRequiredError.new(
              "no live execution owner for #{request.execution_id}; durable rehydration is required"
            )
          )
          return
        end

        unless state.agent.equal?(@agent) && state.execution.status == :suspended
          fail_task(
            request.result_task,
            ArgumentError.new(
              "execution is not a suspended execution of this agent: #{request.execution_id}"
            )
          )
          return
        end

        if request.result_task.is_a?(ApprovalOperation) && (parent_wait = request.result_task.parent_wait)
          unless parent_wait.current? && !@suspended_cancellation
            return fail_task(request.result_task, Phronomy::AgentBusyError.new("Hosted decision requires a restored child wait"))
          end
          request.result_task.hosted_context&.validate_live!
        end

        approval = state.execution.approval_request || {}
        current_request_id = approval["id"] || approval[:id]
        unless current_request_id.to_s == request.approval_request_id
          fail_task(
            request.result_task,
            ArgumentError.new(
              "approval request does not match execution #{request.execution_id}"
            )
          )
          return
        end

        operation = capture_approval_resume(state, request)
        retained_approval = retained_approval_eligible?(state, request)
        resume_transition_started = false
        submitted = false
        begin
          environment.registry.mark_agent_execution_admission(
            @agent.agent_id,
            execution_id: state.execution_id,
            state: :resuming,
            expected_state: :suspended
          )
        rescue Phronomy::AgentBusyError => error
          return fail_task(request.result_task, error)
        end
        suspended_cancellation = clear_suspended_cancellation
        resume_transition_started = true
        if retained_approval
          return ApprovalRecoveryOperation.new(agent: @agent, coordinator: self,
            environment: environment, command: operation, request: request,
            invocation: state.invocation, suspended_cancellation: suspended_cancellation,
            committer: @approval_resume_commit).start
        end
        task = environment.submit(admission: :immediate) do
          @approval_resume_commit.commit(operation)
        end
        submitted = true
        request.result_task.track(task) if request.result_task.respond_to?(:track)
        task.on_complete do |result, error|
          ready = ResumeCommitReady.new(
            coordinator: self,
            request: request,
            operation: operation,
            result: result,
            error: error
          )
          fail_task(request.result_task, runtime_rejected_error(:resume_commit)) unless
            post_control(environment, ready)
        end
      rescue => error
        if resume_transition_started
          environment.registry.mark_agent_execution_admission(
            @agent.agent_id,
            execution_id: state.execution_id,
            state: submitted ? :recovery_required : :suspended
          )
          if !submitted && suspended_cancellation
            bind_suspended_cancellation(*suspended_cancellation.first(3))
          end
        end
        fail_task(request.result_task, error)
        raise unless resume_transition_started
      end

      # A live wait keeps its original cancellation authority. A restored hosted
      # child instead carries the exact parent's committed wait and saved proof.
      # Reservation content remains opaque to Agent and is compared in full.
      def retained_approval_eligible?(state, request)
        return false unless state.invocation && state.fsm_session_id.nil?
        participant = state.invocation.config[:phronomy_execution_participant]
        supported = if participant
          participant.respond_to?(:approval_recovery_supported?, true) &&
            participant.send(:approval_recovery_supported?, execution: state.execution, persistence: @agent.persistence)
        else
          !state.execution.metadata["execution_extension"]
        end
        return false unless supported
        binding = @suspended_cancellation
        task = request.result_task
        if task.is_a?(ApprovalOperation) && task.parent_wait
          !binding && task.hosted_context && task.parent_wait.current?
        else
          # Rehydration installs the exact suspended invocation and admission
          # without an original observation to bind. Preserve that distinction.
          !binding || (binding[0].to_s == state.execution_id.to_s && binding[1].equal?(state.invocation))
        end
      end

      def approval_recovery_failed_on_event_loop(owner, _failure)
        environment = owner.environment
        assert_event_loop!(environment)
        return unless environment.registry.owns_approval_operation?(owner)
        environment.registry.mark_agent_execution_admission(@agent.agent_id,
          execution_id: owner.execution_id, state: :recovery_required)
      end

      def restore_retained_approval_on_event_loop(owner)
        environment = owner.environment
        registry = environment.registry
        assert_event_loop!(environment)
        state = registry.agent_execution_state(owner.execution_id)
        unless registry.owns_approval_operation?(owner) && state.fsm_session_id.nil? &&
            state.execution.to_h == owner.command.execution.to_h &&
            @agent.send(:__root_for_operation).to_h == owner.command.root.to_h
          raise Phronomy::Persistence::StateConflictError, "Original approval wait changed before restoration"
        end
        owner.validate_hosted_authority!
        registry.mark_agent_execution_admission(@agent.agent_id,
          execution_id: owner.execution_id, state: :suspended)
        binding = owner.suspended_cancellation
        bind_suspended_cancellation(*binding.first(3)) if binding
        owner.application_applied!
        owner.continuation_completed!(:restored)
        if owner.captured_cancellation_requested?
          if binding
            cancel_suspended_on_event_loop(owner.execution_id)
          else
            # A restored wait has no original observation or cancellation
            # subscription. Its captured durable cancellation still owns the
            # same terminal continuation; do not fabricate a new live wait.
            finish_on_event_loop(owner.execution_id, owner.request.result_task,
              owner.invocation, Phronomy::CancellationError.new("Agent execution cancelled during approval"),
              fsm_session_id: nil)
          end
        end
      end

      def build_retained_approval_task(name:, parent_wait:, hosted_context:)
        ApprovalOperation.new(agent: @agent, name: name,
          parent_wait: parent_wait, hosted_context: hosted_context).tap do |task|
          task.on_physical_complete { hosted_context&.release! }
        end
      end

      def apply_retained_approval_on_event_loop(owner, outcome)
        environment = owner.environment
        registry = environment.registry
        assert_event_loop!(environment)
        state = registry.agent_execution_state(owner.execution_id)
        unless registry.owns_approval_operation?(owner) && state.invocation.equal?(owner.invocation)
          raise Phronomy::Error, "Original approval continuation owner changed"
        end
        owner.validate_hosted_authority!
        plan = owner.prepare_continuation
        unless state.fsm_session_id.nil? || state.fsm_session_id.to_s == plan.parent_id.to_s
          raise Phronomy::Error, "Original approval continuation session changed"
        end
        unless owner.applied?
          unless [owner.command.execution.to_h, outcome.execution.to_h].include?(state.execution.to_h) &&
              [owner.command.root.to_h, outcome.root.to_h].include?(@agent.send(:__root_for_operation).to_h)
            raise Phronomy::Persistence::StateConflictError, "Agent live approval pre/post state changed"
          end
          apply_agent_live_state(root: outcome.root, appended_records: [])
          registry.replace_agent_execution(owner.execution_id, execution: outcome.execution)
          registry.mark_agent_execution_admission(@agent.agent_id,
            execution_id: owner.execution_id, state: :executing)
          owner.application_applied!
        end
        # Terminal publication may synchronously unload the Agent. Include the
        # ordinary decision lease in the existing finish-all-waiters barrier.
        registry.register_agent_completion_waiter(owner.execution_id, owner.request.result_task)
        registry.register_agent_completion_waiter(owner.execution_id, owner.continuation_task)
        owner.observe_continuation_once do
          request = owner.request.with(result_task: owner.continuation_task)
          ready = ResumeCommitReady.new(coordinator: self, request: request,
            operation: owner.command, result: outcome, error: nil)
          observe_resumed_execution(ready, state)
        end
        registry.mark_agent_execution_admission(@agent.agent_id,
          execution_id: owner.execution_id, state: :executing)
        plan.resume
        owner.continuation_completed!(:resumed) if plan.complete?
        owner.continue_terminal_if_ready
      end

      def capture_approval_resume(state, request)
        snapshot = if state.invocation
          Phronomy::Values::Immutable.copy(
            ExecutionMetadata.build_tool_batch_snapshot(state.invocation)
          )
        end
        ResumeCommitCommand.new(
          execution_id: state.execution_id,
          expected_execution_revision: state.execution.execution_revision,
          root: @agent.send(:__root_for_operation),
          execution: state.execution,
          approval_request_id: request.approval_request_id,
          approved: request.approved,
          tool_batch_snapshot: snapshot
        )
      end

      def apply_resume_commit_on_event_loop(ready)
        request = ready.request
        operation = ready.operation
        environment = @agent.__execution_environment
        state = environment.registry.agent_execution_state(operation.execution_id)
        unless state && state.agent.equal?(@agent) &&
            state.execution.execution_revision == operation.expected_execution_revision &&
            state.execution.status == :suspended
          fail_task(
            request.result_task,
            Phronomy::Error.new(
              "stale approval resume result for #{operation.execution_id}"
            )
          )
          return
        end

        if ready.error
          environment.registry.mark_agent_execution_admission(
            @agent.agent_id,
            execution_id: operation.execution_id,
            state: :recovery_required
          )
          fail_task(request.result_task, ready.error)
          return
        end

        install_resumed_execution_on_event_loop(ready, environment)
        observe_resumed_execution(ready, state)
        execution_session_runner(@agent.__execution_environment).resume_approval(
          state.invocation, request.result_task,
          approved: request.approved, config: request.config
        )
      rescue => error
        state = environment.registry.agent_execution_state(operation.execution_id) if environment&.executing?
        if state
          begin_terminal_commit_on_event_loop(
            state,
            request.result_task,
            state.invocation,
            error,
            fsm_session_id: state.fsm_session_id
          )
        else
          fail_task(request.result_task, error)
        end
      end

      def install_resumed_execution_on_event_loop(ready, environment)
        request = ready.request
        operation = ready.operation
        apply_agent_live_state(root: ready.result.root, appended_records: [])
        environment.registry.mark_agent_execution_admission(
          @agent.agent_id,
          execution_id: operation.execution_id,
          state: :executing
        )
        environment.registry.replace_agent_execution(
          operation.execution_id,
          execution: ready.result.execution
        )
        environment.registry.register_agent_completion_waiter(
          operation.execution_id,
          request.result_task
        )
      end

      def observe_resumed_execution(ready, state)
        request = ready.request
        operation = ready.operation
        trace_config = state.invocation ?
          state.invocation.config.merge(request.config) : request.config
        trace_mode = state.invocation&.mode ||
          (
            ready.result.execution.metadata[
              ExecutionMetadata::INVOCATION_MODE_KEY
            ] || "invoke"
          ).to_sym
        Phronomy::Tracing::Automatic.observe_task(
          request.result_task,
          "agent.execution",
          usage: ->(value) { value.is_a?(Hash) ? value[:usage]&.to_h&.freeze : nil },
          agent_id: @agent.agent_id,
          execution_id: operation.execution_id,
          mode: trace_mode,
          **@agent.send(:_build_caller_meta, trace_config)
        )
      end

      # Recovery chooses a semantic continuation after resolving saved facts.
      # Execution owns validation, admission, live installation and FSM entry.
      def recover_preparation_on_event_loop(command)
        state = recovered_execution_state!(command)
        unless state.execution.status == :preparing && state.execution.phase.to_sym == :preparing
          raise Phronomy::ExecutionRehydrationRequiredError,
            "initial preparation continuation requires a :preparing execution"
        end
        @agent.__execution_environment.registry.mark_agent_execution_admission(
          @agent.agent_id, execution_id: state.execution_id, state: :executing
        )
        start_initial_preparation_recovery_on_event_loop(
          state.execution, command.result_task, load_completion: command.load_completion
        )
      rescue => error
        fail_task(command.result_task, error)
        command.load_completion.fail(error)
      end

      def continue_recovered_on_event_loop(command)
        environment = @agent.__execution_environment
        registry = environment.registry
        state = recovered_execution_state!(command)
        @recovered_coordination_wait = nil
        validate_recovered_continuation!(state.execution, command.continuation)
        invocation = command.invocation
        unless invocation && invocation.agent.equal?(@agent) &&
            invocation.execution_id.to_s == state.execution_id.to_s
          raise Phronomy::ExecutionRehydrationRequiredError,
            "recovered invocation does not belong to execution #{state.execution_id}"
        end
        if command.continuation == :failed_terminal && !command.error.is_a?(Exception)
          raise Phronomy::ExecutionRehydrationRequiredError,
            "failed recovery continuation requires a failure"
        end

        state = registry.replace_agent_execution(state.execution_id,
          runtime_projection: command.runtime_projection, invocation: invocation, fsm_session_id: nil)
        if command.continuation == :failed_terminal
          begin_terminal_commit_on_event_loop(state, command.result_task, invocation,
            command.error, fsm_session_id: nil)
          return
        end

        registry.mark_agent_execution_admission(@agent.agent_id,
          execution_id: state.execution_id, state: :executing)
        registry.register_agent_completion_waiter(state.execution_id, command.result_task)
        runner = execution_session_runner(environment)
        case command.continuation
        when :approval_rejection
          runner.resume_approval(invocation, command.result_task, approved: false, config: {})
        when :framework_tools
          runner.resume_framework_tools(invocation, command.result_task)
        when :framework_calls, :output
          runner.resume(invocation, command.result_task,
            resume_event: :llm_completed, resume_phase: :calling_llm)
        when :followup
          runner.resume(invocation, command.result_task,
            resume_event: :state_completed, resume_phase: :recording_tool_results)
        end
      end

      def recovered_execution_state!(command)
        state = @agent.__execution_environment.registry.agent_execution_state(command.execution_id)
        unless command.coordinator.equal?(self) && state && state.agent.equal?(@agent) &&
            state.coordinator.equal?(self) && state.execution.active? &&
            state.execution.execution_revision == command.expected_execution_revision &&
            state.fsm_session_id.nil?
          raise Phronomy::ExecutionRehydrationRequiredError,
            "stale recovered execution continuation for #{command.execution_id}"
        end
        state
      end

      def execution_session_runner(environment)
        ExecutionSessionRunner.new(environment: environment, on_complete: ->(**result) {
          deliver_on_event_loop(SessionFinishedCommand.new(coordinator: self, **result))
        })
      end

      def validate_recovered_continuation!(execution, continuation)
        phase = execution.phase.to_sym
        valid = case continuation
        when :framework_tools
          %i[dispatching_tools resuming recovery_tools].include?(phase) && execution.status != :suspended
        when :framework_calls
          %i[recovery_provider_completed recovery_tools_completed].include?(phase) &&
            execution.metadata["framework_calls_pending"]
        when :output
          phase == :recovery_provider_completed && !execution.metadata["framework_calls_pending"]
        when :followup
          phase == :recovery_tools_completed && !execution.metadata["framework_calls_pending"]
        when :failed_terminal
          phase == :recovery_resolved_failed
        when :approval_rejection
          approval = execution.approval_request
          phase == :resuming && !(approval && (approval["approved"] || approval[:approved]))
        end
        return if valid

        raise Phronomy::ExecutionRehydrationRequiredError,
          "invalid recovered continuation #{continuation.inspect} for #{phase.inspect}"
      end

      # ----------------------------------------------------------------------
      # Terminal durable barrier
      # ----------------------------------------------------------------------

      def finish_on_event_loop(execution_id, result_task, invocation, error, fsm_session_id:)
        environment = @agent.__execution_environment
        assert_event_loop!(environment)
        state = environment.registry.agent_execution_state(execution_id)
        return fail_task(result_task, runtime_rejected_error(:terminal)) unless state

        unless state.agent.equal?(@agent) && state.coordinator.equal?(self) &&
            state.fsm_session_id.to_s == fsm_session_id.to_s &&
            state.invocation.equal?(invocation)
          return fail_task(
            result_task,
            Phronomy::Error.new("stale Agent terminal callback for #{execution_id}")
          )
        end

        if (dispatch_owner = environment.registry.dispatch_operation(execution_id))
          # An accepted continuation may finish after its admission reply was
          # lost. The matching session's completion proves the handoff occurred;
          # do not replay dispatch merely to repair the receipt.
          return unless dispatch_owner.continuation_authorized?
          dispatch_owner.continuation_completed!
          dispatch_owner.retire_after_delivery
        end

        if (approval_owner = environment.registry.approval_operation(execution_id))
          handed_off = approval_owner.parent_finished(fsm_session_id) do
            finish_on_event_loop(execution_id, result_task, invocation, error,
              fsm_session_id: fsm_session_id)
          end
          return unless handed_off
        end

        terminal_error = error || invocation&.error
        unless environment.registry.agent_execution_quiescent?(execution_id)
          wait_state = quiescence_sensitive_terminal_error?(terminal_error) ?
            :cancelling : :terminalizing
          environment.registry.mark_agent_execution_admission(
            @agent.agent_id,
            execution_id: execution_id,
            state: wait_state
          )
          environment.registry.defer_agent_terminal_until_quiescent(
            execution_id,
            DeferredTerminalCommand.new(
              coordinator: self,
              execution_id: execution_id.to_s.freeze,
              result_task: result_task,
              invocation: invocation,
              source_error: error,
              fsm_session_id: fsm_session_id.to_s.freeze
            )
          )
          return
        end

        begin_terminal_commit_on_event_loop(
          state,
          result_task,
          invocation,
          error,
          fsm_session_id: fsm_session_id
        )
      end

      def resume_deferred_terminal_on_event_loop(command)
        environment = @agent.__execution_environment
        state = environment.registry.agent_execution_state(command.execution_id)
        unless state && state.agent.equal?(@agent) &&
            state.fsm_session_id.to_s == command.fsm_session_id.to_s &&
            state.invocation.equal?(command.invocation)
          Phronomy::RuntimeSettings.current.logger&.warn(
            "[Phronomy] Dropped stale deferred terminal for #{command.execution_id}"
          )
          return
        end

        unless environment.registry.agent_execution_quiescent?(command.execution_id)
          raise Phronomy::Error,
            "deferred terminal resumed before quiescence for #{command.execution_id}"
        end

        begin_terminal_commit_on_event_loop(
          state,
          command.result_task,
          command.invocation,
          command.source_error,
          fsm_session_id: command.fsm_session_id
        )
      end

      def quiescence_sensitive_terminal_error?(error)
        error.is_a?(Phronomy::CancellationError) ||
          error.is_a?(Phronomy::TimeoutError)
      end

      def begin_terminal_commit_on_event_loop(
        state,
        result_task,
        invocation,
        source_error,
        fsm_session_id:
      )
        if invocation&.phase == :suspended
          snapshot = ExecutionMetadata.build_tool_batch_snapshot(invocation)
          staged_execution = ExecutionMetadata.with_values(
            state.execution,
            ExecutionMetadata::TOOL_BATCH_METADATA_KEY => snapshot
          )
          state = state.class.new(
            **state.to_h.merge(execution: staged_execution)
          )
        end

        operation = build_terminal_operation(
          execution: state.execution,
          root: @agent.send(:__root_for_operation),
          journal_records: @agent.send(:_journal_records_snapshot),
          invocation: invocation,
          source_error: source_error,
          fsm_session_id: fsm_session_id,
          state_required: true
        )
        delivery = TerminalDelivery.new(
          result_task: result_task,
          application_listener: invocation&.event_listener,
          approval_listener: invocation&.approval_listener,
          handoff_request: invocation&.handoff_request,
          handoff_manifest: state.runtime_projection&.manifest
        )
        submit_terminal_operation(operation, delivery)
      end

      def begin_terminal_after_start_failure_on_event_loop(request:, prepared:, error:)
        return deliver_start_failure_on_event_loop(request, error) unless prepared&.execution

        environment = @agent.__execution_environment
        state = environment.registry.agent_execution_state(prepared.execution.execution_id)
        if state && state.agent.equal?(@agent) && state.coordinator.equal?(self)
          # Installation succeeded before session entry failed. Preserve its
          # waiters and physical work until the ordinary terminal barrier ends.
          return finish_on_event_loop(state.execution_id, request.result_task,
            state.invocation, error, fsm_session_id: state.fsm_session_id)
        end

        # A rejected installation does not own a same-ID state or its observers.
        operation = build_terminal_operation(
          execution: prepared.execution,
          root: prepared.root,
          journal_records: @agent.send(:_journal_records_snapshot),
          invocation: nil,
          source_error: error,
          fsm_session_id: nil,
          state_required: false,
          wiring: prepared.config
        )
        delivery = TerminalDelivery.new(
          result_task: request.result_task,
          application_listener: request.on_event,
          approval_listener: request.approval_listener,
          handoff_request: nil,
          handoff_manifest: nil
        )
        submit_terminal_operation(operation, delivery, admission_token: request.admission_token)
      end

      def build_terminal_operation(
        execution:,
        root:,
        journal_records:,
        invocation:,
        source_error:,
        fsm_session_id:,
        state_required:,
        wiring: nil
      )
        TerminalCommitCommand.new(
          execution_id: execution.execution_id.to_s.freeze,
          fsm_session_id: fsm_session_id&.to_s&.freeze,
          expected_execution_revision: execution.execution_revision,
          root: root,
          journal_records: journal_records,
          execution: execution,
          runtime_snapshot: invocation ? invocation.runtime_snapshot : empty_runtime_snapshot,
          terminal_view: terminal_view(invocation, source_error),
          state_required: state_required,
          wiring: (wiring || (invocation ? invocation.config : @agent.__execution_wiring)).dup.freeze
        )
      end

      def build_outcome_committer
        ExecutionOutcomeCommitter.new(agent: @agent, persistence: @agent.persistence)
      end

      def submit_terminal_operation(operation, delivery, admission_token: nil)
        environment = @agent.__execution_environment
        terminal_transition_started = false
        environment.registry.mark_agent_execution_admission(
          @agent.agent_id,
          execution_id: operation.execution_id,
          state: :terminalizing
        )
        terminal_transition_started = true
        if operation.state_required
          environment.registry.register_agent_completion_waiter(
            operation.execution_id,
            delivery.result_task
          )
        end
        recovery_owner = if outcome_recovery_eligible?(operation)
          OutcomeRecoveryOperation
        elsif terminal_recovery_eligible?(operation)
          TerminalRecoveryOperation
        end
        if recovery_owner
          retained = recovery_owner.new(agent: @agent, coordinator: self,
            environment: environment, command: operation, delivery: delivery,
            committer: @outcome_committer, admission_token: admission_token).start
          return TerminalCustody.new(coordinator: self, operation: operation,
            task: nil, retained_owner: retained, error: nil)
        end
        task = environment.submit(admission: :immediate) do
          # Only the operation-specific immutable durable snapshot crosses the
          # worker boundary. AsyncResult/listener delivery state stays outside it.
          @outcome_committer.commit_outcome(operation)
        end
        delivery.result_task.track(task) if delivery.result_task.respond_to?(:track)
        task.on_complete do |outcome, error|
          ready = TerminalCommitReady.new(
            coordinator: self,
            operation: operation,
            delivery: delivery,
            outcome: outcome,
            error: error
          )
          fail_task(delivery.result_task, runtime_rejected_error(:terminal_apply)) unless
            post_control(environment, ready)
        end
        TerminalCustody.new(coordinator: self, operation: operation,
          task: task, retained_owner: nil, error: nil)
      rescue => error
        if terminal_transition_started
          environment.registry.mark_agent_execution_admission(
            @agent.agent_id,
            execution_id: operation.execution_id,
            state: :recovery_required
          )
          fail_task(delivery.result_task, error) unless operation.state_required
          Phronomy::RuntimeSettings.current.logger&.warn(
            "[Phronomy] Agent terminal transition requires recovery for " \
            "#{operation.execution_id}: #{error.class}: #{error.message}"
          )
          return TerminalCustody.new(coordinator: self, operation: operation,
            task: nil, retained_owner: nil, error: error)
        end

        fail_task(delivery.result_task, error)
        raise
      end

      def terminal_recovery_eligible?(operation)
        view = operation.terminal_view
        error = view.source_error || view.block_error || view.invocation_error
        operation.state_required && operation.execution.status == :active &&
          view.phase != :suspended && !view.handoff &&
          !error.is_a?(Phronomy::ExecutionRehydrationRequiredError) &&
          !operation.execution.metadata["execution_extension"] &&
          !operation.wiring[:phronomy_execution_participant]
      end

      # Accepted custody is independent of a participant's private replay
      # capability. The committer alone decides whether proof can be captured.
      def outcome_recovery_eligible?(operation)
        operation.wiring[:phronomy_execution_participant] || operation.standalone_approval_wait?
      end

      # Observation completion is distinct from releasing the retained job.
      def terminal_recovery_failed_on_event_loop(owner, failure)
        environment = owner.environment
        assert_event_loop!(environment)
        return unless environment.registry.owns_terminal_operation?(owner)
        environment.registry.mark_agent_execution_admission(@agent.agent_id,
          execution_id: owner.execution_id, state: :recovery_required)
        if owner.recovery_kind == :outcome
          state = environment.registry.agent_execution_state(owner.execution_id)
          state.invocation.event_listener = nil if state&.invocation
        end
        waiters = terminal_waiters(environment, owner.execution_id, owner.delivery.result_task, registered: owner.command.state_required)
        owner.retain_original_waiters(waiters)
        waiters.each { |task| task.fail(failure) }
        begin
          cause = failure.cause || failure
          Phronomy::RuntimeSettings.current.logger&.warn(
            "[Phronomy] Agent #{owner.recovery_kind} durable outcome requires recovery for " \
            "#{owner.execution_id}: #{cause.class}: #{cause.message}"
          )
        rescue
          # Reporting cannot replace the recovery diagnostic or relinquish custody.
          nil
        end
      end

      # A recovery receipt is applied only to the exact retained incarnation.
      # Local pre/post comparisons make a partial apply or release retry safe;
      # journal records and old application callbacks are never replayed.
      def apply_retained_terminal_on_event_loop(owner, outcome)
        environment = owner.environment
        registry = environment.registry
        command, delivery = owner.command, owner.delivery
        ordinary_delivery = owner.ordinary_delivery?
        apply_retained_outcome_state(owner, outcome, environment)
        unless registry.release_terminal_operation(owner)
          raise Phronomy::Error, "Agent terminal recovery ownership could not be released"
        end
        clear_suspended_cancellation if @suspended_cancellation&.first == command.execution_id
        event_type, result = retained_terminal_delivery(outcome, delivery)
        callback_error = if ordinary_delivery
          payload = (outcome.type == :failed) ? {error: outcome.error} : result
          deliver_terminal(delivery.application_listener, event_type, payload)
        end
        # A closed observer is never reopened; only ordinary delivery invokes
        # its application listener, including the original Handoff payload.
        settle_execution_waiters(environment, command.execution_id, delivery.result_task,
          callback_error, event_type, result, outcome.error, registered: command.state_required)
      end

      def retained_terminal_delivery(outcome, delivery)
        case outcome.type
        when :failed then [terminal_event_type(outcome.error), nil]
        when :handed_off
          [:handoff, outcome.result.merge(handoff_request: delivery.handoff_request,
            _phronomy_handoff_manifest: delivery.handoff_manifest).freeze]
        else [:done, outcome.result]
        end
      end

      def apply_retained_outcome_on_event_loop(owner, outcome)
        return apply_retained_terminal_on_event_loop(owner, outcome) if %i[completed failed handed_off].include?(outcome.type)
        unless %i[coordination_wait suspended].include?(outcome.type)
          raise Phronomy::Error, "Unsupported retained Agent outcome: #{outcome.type.inspect}"
        end
        environment = owner.environment
        command, delivery = owner.command, owner.delivery
        ordinary_delivery = owner.ordinary_delivery?
        state = apply_retained_outcome_state(owner, outcome, environment)
        if outcome.type == :coordination_wait
          begin
            unless environment.registry.release_terminal_operation(owner)
              raise Phronomy::Error, "Agent coordination wait recovery ownership could not be released"
            end
          rescue => error
            # Positive atomic release still requires publication of the saved
            # wait authority when only the local release reply was lost.
            raise error unless owner.released?
          end
          if ordinary_delivery && delivery.result_task.is_a?(OperationResult)
            delivery.result_task.coordination_wait_execution_id = command.execution_id
          end
          if !ordinary_delivery || delivery.result_task.is_a?(FrameworkRecoveryTask)
            @recovered_coordination_wait = RecoveredCoordinationWait.new(self, command.execution_id, outcome.execution.execution_revision)
          end
          terminal_waiters(environment, command.execution_id, delivery.result_task,
            registered: true).each { |task| fail_task(task, outcome.error) }
        else
          apply_retained_approval_wait(owner, outcome, state, environment, command, delivery, ordinary_delivery)
        end
      end

      def apply_retained_approval_wait(owner, outcome, state, environment, command, delivery, ordinary_delivery)
        cancelled = owner.captured_cancellation_requested?
        wait_task = ordinary_delivery ? delivery.result_task : owner.suspension_task
        environment.registry.register_agent_completion_waiter(command.execution_id, wait_task)
        bind_suspended_cancellation(command.execution_id, state.invocation, wait_task)
        begin
          unless environment.registry.resolve_outcome_approval_wait(owner)
            raise Phronomy::Error, "Agent approval wait save ownership could not be resolved"
          end
        rescue => error
          # The registry may have completed its atomic save-owner resolution
          # before a wrapper lost the reply. Still connect captured cancellation
          # to the installed suspended execution in that case.
          raise error unless owner.released?
        end
        publish_approval_wait(command.execution_id, state.invocation, delivery, outcome,
          notify: ordinary_delivery, cancelled: cancelled)
      end

      def apply_retained_outcome_state(owner, outcome, environment)
        registry = environment.registry
        assert_event_loop!(environment)
        unless registry.owns_terminal_operation?(owner) && registry.agent_execution_quiescent?(owner.execution_id)
          raise Phronomy::Error, "Agent #{owner.recovery_kind} recovery ownership or physical quiescence changed"
        end
        command = owner.command
        state = registry.agent_execution_state(owner.execution_id)
        unless command.state_required
          raise Phronomy::Error, "Sessionless outcome acquired a different live session" if state
          apply_retained_sessionless_outcome(owner, outcome)
          return nil
        end
        unless state && state.agent.equal?(@agent) && state.coordinator.equal?(self) &&
            state.fsm_session_id.to_s == owner.fsm_session_id.to_s
          raise Phronomy::Error, "Agent #{owner.recovery_kind} recovery no longer owns the original session"
        end
        if owner.applied?
          unless state.execution.to_h == outcome.execution.to_h &&
              @agent.send(:__root_for_operation).to_h == outcome.root.to_h &&
              @agent.send(:_journal_records_snapshot) == command.journal_records + outcome.appended_records
            raise Phronomy::Persistence::StateConflictError, "Agent live post-state changed before outcome recovery release"
          end
        else
          apply_retained_terminal_state(owner, outcome, state, environment)
          owner.application_applied!
        end
        state
      end

      def apply_retained_sessionless_outcome(owner, outcome)
        command = owner.command
        current_root = @agent.send(:__root_for_operation)
        current_records = @agent.send(:_journal_records_snapshot)
        after_records = command.journal_records + outcome.appended_records
        valid = if owner.applied?
          current_root.to_h == outcome.root.to_h && current_records == after_records
        else
          [command.root.to_h, outcome.root.to_h].include?(current_root.to_h) &&
            [command.journal_records, after_records].include?(current_records)
        end
        unless valid
          raise Phronomy::Persistence::StateConflictError, "Sessionless Agent root or journal changed before outcome apply"
        end
        return if owner.applied?
        apply_agent_live_state(root: outcome.root,
          appended_records: (current_records == command.journal_records) ? outcome.appended_records : [])
        owner.application_applied!
      end

      def apply_retained_terminal_state(owner, outcome, state, environment)
        command = owner.command
        unless state.execution.to_h == owner.live_execution_before.to_h || state.execution.to_h == outcome.execution.to_h
          raise Phronomy::Persistence::StateConflictError, "Agent live execution changed before terminal recovery apply"
        end
        before_records = command.journal_records
        after_records = before_records + outcome.appended_records
        current_records = @agent.send(:_journal_records_snapshot)
        current_root = @agent.send(:__root_for_operation)
        unless [before_records, after_records].include?(current_records) &&
            [command.root.to_h, outcome.root.to_h].include?(current_root.to_h)
          raise Phronomy::Persistence::StateConflictError, "Agent live root or journal changed before terminal recovery apply"
        end
        apply_agent_live_state(root: outcome.root,
          appended_records: (current_records == before_records) ? outcome.appended_records : [])
        state.invocation&.acknowledge_runtime_snapshot(command.runtime_snapshot)
        environment.registry.replace_agent_execution(command.execution_id,
          execution: outcome.execution, fsm_session_id: state.fsm_session_id)
      end

      def terminal_view(invocation, source_error)
        TerminalView.new(
          phase: invocation&.phase,
          output: invocation&.output,
          response: invocation&.final_response,
          output_contract: invocation&.output_contract,
          usage: invocation&.usage,
          approval_request: invocation&.approval_request,
          rejected: invocation ? !!invocation.rejected : false,
          input_blocked: invocation ? invocation.input_blocked? : false,
          output_blocked: invocation ? invocation.output_blocked? : false,
          block_error: invocation&.block_error,
          invocation_error: invocation&.error,
          handoff: handoff_terminal_view(invocation&.handoff_request),
          callback_failure: invocation&.callback_failure,
          source_error: source_error,
          cancel_requested: invocation&.config&.fetch(:cancellation_token, nil)&.cancelled? || false
        )
      end

      def handoff_terminal_view(request) = request

      def empty_runtime_snapshot
        {llm_results: [].freeze, runtime_events: [].freeze, active_call: nil}.freeze
      end

      def apply_terminal_commit_on_event_loop(ready)
        operation = ready.operation
        delivery = ready.delivery
        environment = @agent.__execution_environment
        state = environment.registry.agent_execution_state(operation.execution_id) if operation.state_required

        if operation.state_required
          unless state && state.agent.equal?(@agent) &&
              state.execution.execution_revision == operation.expected_execution_revision &&
              state.fsm_session_id.to_s == operation.fsm_session_id.to_s
            Phronomy::RuntimeSettings.current.logger&.warn(
              "[Phronomy] Dropped stale Agent terminal result for #{operation.execution_id}"
            )
            return
          end
        end

        if ready.error
          handle_terminal_commit_error_on_event_loop(ready, state, environment)
          return
        end

        apply_terminal_outcome_state_on_event_loop(ready, state, environment)
        outcome = ready.outcome
        case outcome.type
        when :coordination_wait
          release_coordination_wait_on_event_loop(ready, state, environment)
        when :suspended
          suspend_execution_on_event_loop(ready, state, environment)
        when :completed
          deliver_completed_execution_on_event_loop(ready, state, environment)
        when :handed_off
          deliver_handoff_on_event_loop(ready, state, environment)
        when :failed
          deliver_failed_execution_on_event_loop(ready, state, environment)
        else
          fail_task(
            delivery.result_task,
            Phronomy::Error.new("unknown terminal outcome: #{outcome.type.inspect}")
          )
        end
      end

      def handle_terminal_commit_error_on_event_loop(ready, state, environment)
        operation = ready.operation
        delivery = ready.delivery
        if operation.execution.metadata["reservation"] || operation.execution.metadata["execution_extension"]
          release_terminal_ownership(environment, operation.execution_id, state)
          terminal_waiters(environment, operation.execution_id, delivery.result_task,
            registered: operation.state_required).each do |task|
            fail_task(task, ready.error)
          end
          return
        end
        environment.registry.mark_agent_execution_admission(
          @agent.agent_id,
          execution_id: operation.execution_id,
          state: :recovery_required
        )
        fail_task(delivery.result_task, ready.error) unless operation.state_required
        Phronomy::RuntimeSettings.current.logger&.warn(
          "[Phronomy] Agent terminal durable outcome requires recovery for " \
          "#{operation.execution_id}: #{ready.error.class}: #{ready.error.message}"
        )
      end

      def apply_terminal_outcome_state_on_event_loop(ready, state, environment)
        operation = ready.operation
        outcome = ready.outcome
        apply_agent_live_state(
          root: outcome.root,
          appended_records: outcome.appended_records
        )
        if state
          state.invocation&.acknowledge_runtime_snapshot(operation.runtime_snapshot)
          environment.registry.replace_agent_execution(
            operation.execution_id,
            execution: outcome.execution,
            fsm_session_id: (outcome.type == :suspended) ? nil : state.fsm_session_id
          )
        end
      end

      def release_coordination_wait_on_event_loop(ready, state, environment)
        operation = ready.operation
        delivery = ready.delivery
        outcome = ready.outcome
        release_terminal_ownership(environment, operation.execution_id, state)
        if delivery.result_task.is_a?(OperationResult)
          delivery.result_task.coordination_wait_execution_id = operation.execution_id
        elsif delivery.result_task.is_a?(FrameworkRecoveryTask)
          @recovered_coordination_wait = RecoveredCoordinationWait.new(self, operation.execution_id, outcome.execution.execution_revision)
        end
        terminal_waiters(environment, operation.execution_id, delivery.result_task,
          registered: operation.state_required).each { |task| fail_task(task, outcome.error) }
      end

      def suspend_execution_on_event_loop(ready, state, environment)
        operation = ready.operation
        delivery = ready.delivery
        outcome = ready.outcome
        environment.registry.mark_agent_execution_admission(
          @agent.agent_id,
          execution_id: operation.execution_id,
          state: :suspended
        )
        bind_suspended_cancellation(operation.execution_id, state.invocation, delivery.result_task)
        publish_approval_wait(operation.execution_id, state.invocation, delivery, outcome)
      end

      def publish_approval_wait(execution_id, invocation, delivery, outcome, notify: true, cancelled: false)
        if cancelled || invocation.cancellation_requested?
          cancel_suspended_on_event_loop(execution_id)
          return
        end
        return unless notify

        dispatch_approval_listener(delivery.approval_listener, outcome.approval_request)
        callback_error = deliver_terminal(
          delivery.application_listener,
          :approval_required,
          request: outcome.approval_request
        )
        report_nonterminal_callback_error(
          callback_error,
          :approval_required,
          outcome.result
        )
        Array(invocation.config[:phronomy_exact_observers]).each do |task|
          fail_task(task, Phronomy::ExecutionRehydrationRequiredError.new("Execution #{execution_id} requires approval"))
        end
      end

      # Suspension closes the FSM session, but not the logical execution.
      # Keep cancellation connected until approval resumes or the owner terminates.
      def bind_suspended_cancellation(execution_id, invocation, result_task)
        clear_suspended_cancellation
        subscriptions = Phronomy::Concurrency::Subscriptions.new
        @suspended_cancellation = [execution_id, invocation, result_task, subscriptions]
        subscriptions.result(result_task) { subscriptions.close }
        environment = @agent.__execution_environment
        subscriptions.cancellation(invocation.config[:cancellation_token]) do
          post_control(environment, SuspensionCancelledCommand.new(coordinator: self, execution_id: execution_id))
        end
      end

      def clear_suspended_cancellation
        record = @suspended_cancellation
        @suspended_cancellation = nil
        record&.last&.close
        record
      end

      def cancel_suspended_on_event_loop(execution_id)
        record = @suspended_cancellation
        return unless record && record.first == execution_id
        state = @agent.__execution_environment.registry.agent_execution_state(execution_id)
        return unless state && state.execution.status == :suspended &&
          state.invocation.equal?(record[1]) && state.fsm_session_id.nil?

        @agent.__execution_environment.registry.mark_agent_execution_admission(
          @agent.agent_id, execution_id: execution_id, state: :cancelling,
          expected_state: :suspended
        )
        clear_suspended_cancellation
        finish_on_event_loop(execution_id, record[2], state.invocation,
          Phronomy::CancellationError.new("Agent execution cancelled during approval"),
          fsm_session_id: nil)
      rescue Phronomy::AgentBusyError
        # A resume/terminal transition already owns this suspended boundary.
        nil
      end

      def deliver_completed_execution_on_event_loop(ready, state, environment)
        operation = ready.operation
        delivery = ready.delivery
        outcome = ready.outcome
        release_terminal_ownership(environment, operation.execution_id, state)
        callback_error = deliver_terminal(delivery.application_listener, :done, outcome.result)
        settle_execution_waiters(
          environment, operation.execution_id, delivery.result_task,
          callback_error, :done, outcome.result, registered: operation.state_required
        )
      end

      def deliver_handoff_on_event_loop(ready, state, environment)
        operation = ready.operation
        delivery = ready.delivery
        outcome = ready.outcome
        release_terminal_ownership(environment, operation.execution_id, state)
        result = outcome.result.merge(
          handoff_request: delivery.handoff_request,
          _phronomy_handoff_manifest: delivery.handoff_manifest
        ).freeze
        callback_error = deliver_terminal(delivery.application_listener, :handoff, result)
        settle_execution_waiters(
          environment, operation.execution_id, delivery.result_task,
          callback_error, :handoff, result, registered: operation.state_required
        )
      end

      def deliver_failed_execution_on_event_loop(ready, state, environment)
        operation = ready.operation
        delivery = ready.delivery
        outcome = ready.outcome
        release_terminal_ownership(environment, operation.execution_id, state)
        type = terminal_event_type(outcome.error)
        callback_error = deliver_terminal(
          delivery.application_listener,
          type,
          error: outcome.error
        )
        settle_execution_waiters(
          environment, operation.execution_id, delivery.result_task,
          callback_error, type, nil, outcome.error, registered: operation.state_required
        )
      end

      def release_terminal_ownership(environment, execution_id, state)
        registry = environment.registry
        clear_suspended_cancellation if @suspended_cancellation&.first == execution_id
        registry.release_agent_execution(execution_id) if state
        registry.release_agent_execution_admission(@agent.agent_id, execution_id: execution_id)
      end

      # ----------------------------------------------------------------------
      # EventLoop validation/apply helpers
      # ----------------------------------------------------------------------

      def authoritative_state_for_operation(
        execution_id:,
        fsm_session_id:,
        expected_execution_revision:,
        expected_fsm_state:
      )
        environment = @agent.__execution_environment
        state = environment.registry.agent_execution_state(execution_id)
        authoritative = state &&
          state.agent.equal?(@agent) &&
          state.execution.execution_revision == expected_execution_revision &&
          state.fsm_session_id.to_s == fsm_session_id.to_s &&
          environment.session_phase(fsm_session_id) == expected_fsm_state
        return state if authoritative

        Phronomy::RuntimeSettings.current.logger&.warn(
          "[Phronomy] Dropped stale Agent operation result: " \
          "execution_id=#{execution_id} fsm_session_id=#{fsm_session_id}"
        )
        nil
      rescue
        nil
      end

      def validate_live_session!(state, invocation, fsm_session_id)
        unless state && state.agent.equal?(@agent) &&
            state.invocation.equal?(invocation) &&
            state.fsm_session_id.to_s == fsm_session_id.to_s
          raise Phronomy::Error,
            "Agent operation does not belong to the current live FSMSession"
        end
      end

      def apply_agent_live_state(root:, appended_records:)
        environment = @agent.__execution_environment
        assert_event_loop!(environment)
        @agent.send(:_append_journal_records, appended_records)
        @agent.__replace_root(root)
      end

      def assert_event_loop!(environment)
        return if environment.executing?

        raise Phronomy::Error,
          "ExecutionCoordinator live-state apply must run on EventLoop"
      end

      def deliver_terminal(listener, type, payload)
        return nil unless listener

        @agent.send(
          :_deliver_stream_event,
          listener,
          StreamEvent.new(type: type, payload: payload)
        )
      end

      def dispatch_approval_listener(listener, request)
        return unless listener

        Phronomy::Invocation.run_async do
          listener.call(request)
        end.on_complete do |_value, error|
          report_approval_dispatch_failure(error) if error
        end
      rescue => error
        report_approval_dispatch_failure(error)
      end

      def report_approval_dispatch_failure(error)
        Phronomy::RuntimeSettings.current.logger&.warn(
          "[Phronomy] approval listener dispatch failed: #{error.class}: #{error.message}"
        )
      end

      def settle_execution_waiters(
        environment, execution_id, fallback_task, callback_error, event_type,
        result, execution_error = nil, registered: true
      )
        waiters = terminal_waiters(environment, execution_id, fallback_task, registered: registered)
        # All these waiters observe the same terminal execution. A synchronous
        # completion callback may request unload immediately, so acknowledge
        # every finished operation before publishing any logical result. Each
        # OperationResult still retains its lease until tracked physical work
        # ends; unrelated operations remain protected by their own leases.
        waiters.each { |task| task.finish_operation! if task.respond_to?(:finish_operation!) }
        waiters.each do |task|
          settle_after_terminal(
            task, callback_error, event_type, result, execution_error
          )
        end
      end

      def terminal_waiters(environment, execution_id, fallback_task, registered:)
        return [fallback_task] unless registered

        environment.registry.take_agent_completion_waiters(execution_id, fallback: fallback_task)
      end

      def report_nonterminal_callback_error(callback_error, event_type, result)
        return unless callback_error

        @agent.send(
          :_report_stream_callback_error,
          callback_error,
          event: StreamEvent.new(type: event_type, payload: result),
          execution_id: result&.fetch(:execution_id, nil),
          callback_error_policy: Phronomy::Agent::Settings.current.stream_callback_error_policy
        )
      end

      def settle_after_terminal(
        result_task,
        callback_error,
        event_type,
        result,
        execution_error = nil
      )
        if callback_error
          policy = Phronomy::Agent::Settings.current.stream_callback_error_policy
          @agent.send(
            :_report_stream_callback_error,
            callback_error,
            event: StreamEvent.new(
              type: event_type,
              payload: result || {error: execution_error}
            ),
            execution_id: result&.fetch(:execution_id, nil),
            callback_error_policy: policy
          )
          if policy == :fail_task && execution_error.nil?
            return fail_task(
              result_task,
              @agent.send(
                :_build_stream_callback_error,
                event_type: event_type,
                callback_error: callback_error,
                result: result
              )
            )
          end
        end
        if execution_error
          if execution_error.is_a?(Phronomy::CancellationError)
            result_task.finish_operation! if result_task.respond_to?(:finish_operation!)
            result_task.cancel!(execution_error)
          else
            fail_task(result_task, execution_error)
          end
        else
          complete_task(result_task, result)
        end
      end

      def terminal_event_type(error)
        return :timeout if error.is_a?(Phronomy::TimeoutError)
        return :cancelled if error.is_a?(Phronomy::CancellationError)

        :error
      end

      def post_control(environment, command)
        admission = command.is_a?(StartCommand) || command.is_a?(ResumeCommand)
        completion = case command
        when StartCommand, ResumeCommand then command.result_task
        when ResumeCommitReady then command.request.result_task
        when InitialPreparationRecoveryReady then command.load_completion
        when TerminalCommitReady then command.delivery.result_task
        when DeferredTerminalCommand then command.result_task
        end
        environment.receiver.post(command,
          admission: admission, completion: completion)
      rescue Phronomy::RuntimeShutdownError
        false
      end

      def runtime_rejected_error(operation)
        Phronomy::RuntimeShutdownError.new(
          "EventLoop is not accepting Agent #{operation} control delivery"
        )
      end

      def complete_task(task, result)
        @agent.send(:_complete_result_task, task, result)
      end

      def fail_task(task, error)
        @agent.send(:_fail_result_task, task, error)
      end
    end
  end
end
