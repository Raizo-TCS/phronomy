# frozen_string_literal: true

require_relative "recovery_support"

module Phronomy
  module Agent
    # Durable Agent Recovery owner/resolver.
    #
    # This class owns Agent-specific restart hydration and factual resolution.
    # Agent recovery semantics remain in RecoveryRules.
    # @api private
    class RecoveryCoordinator
      class ResolutionOutcomeUnknownError < Phronomy::Error
        attr_reader :original_error, :intended_result

        def initialize(original_error, intended_result)
          @original_error = original_error
          @intended_result = intended_result
          super(
            "Recovery resolution Persistence outcome is unknown: " + "#{original_error.class}: #{original_error.message}"
          )
          set_backtrace(original_error.backtrace)
        end
      end
      private_constant :ResolutionOutcomeUnknownError

      # Positive acknowledgement from the original serial receiver that its
      # failed installation has no remaining local execution authority.
      RejectedInstallation = Data.define(:error)
      private_constant :RejectedInstallation

      InstallCommand = Data.define(
        :coordinator, :plan, :completion, :owner_token
      )
      ResolveCommand = Data.define(
        :coordinator, :execution_id, :expected_execution_revision,
        :subject, :outcome, :result, :failure, :completion
      )
      ResolveReady = Data.define(
        :coordinator, :request, :operation, :result, :error
      )
      ResolutionOperation = Data.define(
        :execution, :root, :subject, :outcome, :result, :failure
      )
      ResolutionResult = Data.define(:execution)
      ResolutionPreparation = Data.define(:execution, :material, :error)
      RecoveryMaterial = Data.define(:output_contract, :projection, :messages, :assistant_message, :output, :usage, :response, :cancellation_requested)
      RecoveryPlan = Data.define(
        :execution, :root, :manifest, :base_manifest,
        :projection, :classification, :material
      )

      attr_reader :agent

      def initialize(agent)
        @agent = agent
        @environment = agent.__execution_environment
      end

      def recover_on_load!
        active = agent.persistence.transaction do |tx|
          Array(tx.executions.list_active(agent.agent_id))
        end
        if active.length > 1
          raise Phronomy::Persistence::StateConflictError,
            "multiple active AgentExecutions exist for #{agent.agent_id}"
        end
        return agent if active.empty?

        execution = active.first
        unless execution.agent_id.to_s == agent.agent_id.to_s
          raise Phronomy::Persistence::StateConflictError,
            "active AgentExecution belongs to another Agent: #{execution.agent_id}"
        end

        coordination = execution.metadata["reservation"] || execution.metadata["execution_extension"]
        if coordination && agent.__execution_wiring.empty?
          return agent
        end

        if (raw = execution.metadata["execution_extension"])
          extension = ExecutionExtensionState.from_h(raw)
          binding = agent.__execution_wiring[:phronomy_execution_participant]&.binding
          unless binding && binding.binding_key == extension.binding_key && binding.binding_version == extension.binding_version
            raise Phronomy::ExecutionRehydrationRequiredError, "Execution #{execution.execution_id} needs its current participant binding"
          end
        end
        plan = prepare_plan(execution)
        classification = plan.classification
        if classification.disposition ==
            Phronomy::Agent::RecoveryRules::RESOLUTION_REQUIRED &&
            !agent.send(:_phronomy_event_listener)
          raise Phronomy::ConfigurationError,
            "Agent #{agent.agent_id.inspect} requires Recovery resolution; " \
            "load must register on_event"
        end
        if execution.status == :suspended && !cancelling_approval?(plan) &&
            !agent.send(:_phronomy_event_listener)
          raise Phronomy::ConfigurationError,
            "Agent #{agent.agent_id.inspect} has a pending approval; " \
            "load must register on_event"
        end

        completion = Phronomy::AsyncResult.deferred(
          name: "agent-recovery-load:#{execution.execution_id}"
        )
        command = InstallCommand.new(
          coordinator: self,
          plan: plan,
          completion: completion,
          owner_token: Object.new.freeze
        )
        yield(agent) if block_given?
        unless post_control(command)
          yield(nil) if block_given?
          completion.fail(
            Phronomy::RuntimeShutdownError.new(
              "EventLoop rejected Agent Recovery installation"
            )
          )
        end
        result = completion.wait_result
        if result.is_a?(RejectedInstallation)
          yield(nil) if block_given?
          raise result.error
        end
        agent
      end

      def resolve(
        execution_id,
        expected_execution_revision:,
        subject:,
        outcome:,
        result: Phronomy::Agent::RecoveryRules::MISSING,
        error: Phronomy::Agent::RecoveryRules::MISSING
      )
        agent.send(:__assert_live_agent!)
        normalized_outcome = Phronomy::Agent::RecoveryRules.normalize_outcome(outcome)
        result_present = !result.equal?(Phronomy::Agent::RecoveryRules::MISSING)
        error_present = !error.equal?(Phronomy::Agent::RecoveryRules::MISSING)
        Phronomy::Agent::RecoveryRules.validate_resolution_material!(
          outcome: normalized_outcome,
          result_present: result_present,
          error_present: error_present
        )

        normalized_subject =
          Phronomy::Agent::RecoveryRules.normalize_subject(subject)
        canonical_result = if result_present
          if normalized_subject[:type] == :llm_call &&
              normalized_outcome == :succeeded
            RecoverySupport.normalize_provider_outcome(result).to_h
          else
            RecoverySupport.canonical_copy(result)
          end
        end
        failure = error_present ?
          RecoverySupport.resolution_failure(error) : nil

        completion = OperationResult.new(agent: agent,
          name: "agent-recovery-resolve:#{execution_id}")
        command = ResolveCommand.new(
          coordinator: self,
          execution_id: execution_id.to_s.freeze,
          expected_execution_revision:
            Integer(expected_execution_revision),
          subject: normalized_subject,
          outcome: normalized_outcome,
          result: canonical_result,
          failure: failure,
          completion: completion
        )
        unless post_control(command)
          agent.send(:_fail_result_task, completion,
            Phronomy::RuntimeShutdownError.new("EventLoop rejected Agent Recovery resolution"))
        end
        completion
      rescue => caught
        completion ||= Phronomy::AsyncResult.deferred(
          name: "agent-recovery-resolve:#{execution_id}"
        )
        agent.send(:_fail_result_task, completion, caught)
        completion
      end

      def deliver_on_event_loop(command)
        case command
        when InstallCommand
          install_on_event_loop(command)
        when ResolveCommand
          begin_resolve_on_event_loop(command)
        when ResolveReady
          apply_resolve_on_event_loop(command)
        else
          raise Phronomy::Error,
            "unknown Recovery control command: #{command.class}"
        end
      end

      private

      def post_control(command)
        admission = command.is_a?(InstallCommand) || command.is_a?(ResolveCommand)
        completion = admission ? command.completion : command.request.completion
        begin
          receiver = @environment.receiver
        rescue Phronomy::RuntimeShutdownError
          return false
        end
        receiver.post(command, admission: admission, completion: completion)
      end
    end
  end
end

require_relative "recovery_coordinator/installation"
require_relative "recovery_coordinator/resolution"
require_relative "recovery_coordinator/continuation"

module Phronomy
  module Agent
    class RecoveryCoordinator
      include Installation
      include Resolution
      include Continuation
    end
  end
end
