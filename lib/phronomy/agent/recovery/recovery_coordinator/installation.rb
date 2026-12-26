# frozen_string_literal: true

module Phronomy
  module Agent
    class RecoveryCoordinator
      # Installation portion of durable Agent Recovery.
      # @api private
      module Installation
        private

        def framework_batch?(execution)
          return false unless %i[dispatching_tools resuming recovery_tools].include?(execution.phase.to_sym)
          return false if execution.status == :suspended
          entries = Array(execution.metadata[ExecutionMetadata::TOOL_BATCH_METADATA_KEY])
          pending = entries.reject { |entry| %w[completed rejected failed cancelled].include?(entry.fetch("status")) }
          !pending.empty? && pending.all? do |entry|
            entry.fetch("status") == "authorized" && agent.__framework_tool_replayable?(entry.fetch("tool_name"))
          end
        end

        # Framework operations never become Application factual questions. In a
        # mixed batch, external facts are resolved first; authorized framework
        # slots then resume through their normal Tool sessions.
        def coordination_recovery_descriptor(execution)
          metadata = execution.metadata.dup
          if metadata[ExecutionMetadata::TOOL_BATCH_METADATA_KEY]
            metadata[ExecutionMetadata::TOOL_BATCH_METADATA_KEY] = metadata[ExecutionMetadata::TOOL_BATCH_METADATA_KEY].sort_by do |entry|
              agent.__framework_tool_replayable?(entry.fetch("tool_name")) ? 1 : 0
            end
          end
          if (recovery = metadata[ExecutionMetadata::RECOVERY_METADATA_KEY]) && recovery["subjects"]
            metadata[ExecutionMetadata::RECOVERY_METADATA_KEY] = recovery.merge("subjects" => recovery["subjects"].sort_by do |entry|
              agent.__framework_tool_replayable?(entry.fetch("tool_name")) ? 1 : 0
            end)
          end
          RecoverySupport.recovery_descriptor(execution.with(execution_revision: execution.execution_revision,
            updated_at: execution.updated_at, metadata: metadata))
        end

        def prepare_plan(execution)
          root = agent.send(:__root_for_operation)
          manifest_ref = execution.metadata["manifest_ref"]
          base_ref = execution.metadata["base_manifest_ref"] ||
            manifest_ref
          manifest = base_manifest = projection = nil
          if manifest_ref
            manifest, projection =
              SavedContextReader.materialize_projection(
                agent,
                manifest_ref
              )
            base_manifest = if base_ref.to_s == manifest_ref.to_s
              manifest
            else
              SavedContextReader.manifest_from_ref(agent, base_ref)
            end
          end

          classification = classify(execution)
          RecoveryPlan.new(
            execution: execution,
            root: root,
            manifest: manifest,
            base_manifest: base_manifest,
            projection: projection,
            classification: classification,
            material: prepare_recovery_material(execution, projection: projection)
          )
        end

        def classify(execution)
          if framework_batch?(execution)
            return Phronomy::Agent::RecoveryRules::Classification.new(disposition: Phronomy::Agent::RecoveryRules::RESUMABLE, reason: :framework_tools)
          end
          if execution.status == :preparing &&
              execution.phase.to_sym == :preparing
            unless execution.metadata["preparation_replayable"] == true
              raise Phronomy::ExecutionRehydrationRequiredError,
                "execution #{execution.execution_id} is :preparing but replay safety " \
                  "was not durably established"
            end
            return Phronomy::Agent::RecoveryRules::Classification.new(
              disposition: Phronomy::Agent::RecoveryRules::RESUMABLE,
              reason: :initial_preparation
            )
          end

          if execution.status == :suspended &&
              execution.phase.to_sym == :approval
            return Phronomy::Agent::RecoveryRules::Classification.new(
              disposition: Phronomy::Agent::RecoveryRules::RESUMABLE,
              reason: :approval_wait,
              facts: {
                approval_request_id:
                  execution.approval_request &&
                    (
                      execution.approval_request["id"] ||
                      execution.approval_request[:id]
                    )
              }.compact
            )
          end

          case execution.phase.to_sym
          when :recovery_provider_completed,
            :recovery_tools_completed,
            :recovery_resolved_failed
            return Phronomy::Agent::RecoveryRules::Classification.new(
              disposition: Phronomy::Agent::RecoveryRules::RESUMABLE,
              reason: execution.phase
            )
          when :resuming
            approved = execution.approval_request &&
              (
                execution.approval_request["approved"] ||
                execution.approval_request[:approved]
              )
            unless approved
              return Phronomy::Agent::RecoveryRules::Classification.new(
                disposition: Phronomy::Agent::RecoveryRules::RESUMABLE,
                reason: :approval_rejection_committed
              )
            end
          end

          descriptor = coordination_recovery_descriptor(
            execution
          )
          if descriptor
            return Phronomy::Agent::RecoveryRules::Classification.new(
              disposition: Phronomy::Agent::RecoveryRules::RESOLUTION_REQUIRED,
              reason: descriptor.fetch(:reason),
              subject: descriptor.fetch(:subject),
              allowed_outcomes:
                descriptor.fetch(:allowed_outcomes),
              facts: descriptor.fetch(:facts)
            )
          end

          raise Phronomy::ExecutionRehydrationRequiredError,
            "execution #{execution.execution_id} is not at an restart-safe durable continuation point " \
            "(status=#{execution.status.inspect}, phase=#{execution.phase.inspect})"
        end

        def install_on_event_loop(command)
          environment = @environment
          plan = command.plan
          execution = plan.execution
          registry = environment.registry
          main = agent.send(:execution_coordinator_for, agent.__execution_wiring)

          registry.admit_agent_execution(
            agent.agent_id,
            owner_token: command.owner_token
          )
          registry.bind_agent_execution_admission(
            agent.agent_id,
            owner_token: command.owner_token,
            execution_id: execution.execution_id
          )

          invocation = nil
          if execution.status == :suspended || execution.phase.to_sym == :resuming
            invocation = InvocationRestorer.build_invocation_for_suspended(
              agent, execution, plan.projection, main, agent.send(:_phronomy_event_listener),
              assistant_message: plan.material.assistant_message, output_contract: plan.material.output_contract,
              cancellation_requested: plan.material.cancellation_requested
            )
          end

          registry.install_agent_execution(
            execution_id: execution.execution_id,
            agent: agent,
            coordinator: main,
            execution: execution,
            runtime_projection: plan.projection,
            base_manifest: plan.base_manifest,
            invocation: invocation,
            fsm_session_id: nil
          )

          if execution.status == :suspended
            registry.mark_agent_execution_admission(
              agent.agent_id,
              execution_id: execution.execution_id,
              state: :suspended
            )
            notify_restored_approval(execution, invocation) unless cancelling_approval?(plan)
            if standalone_approval?(execution)
              main.deliver_on_event_loop(ExecutionCoordinator::RestoreApprovalWait.new(
                coordinator: main, execution_id: execution.execution_id, invocation: invocation
              ))
            end
            agent.send(:_complete_result_task, command.completion, agent)
            return
          end

          case plan.classification.disposition
          when Phronomy::Agent::RecoveryRules::RESOLUTION_REQUIRED
            registry.mark_agent_execution_admission(
              agent.agent_id,
              execution_id: execution.execution_id,
              state: :recovery_required
            )
            payload = RecoverySupport.event_payload(
              execution,
              {
                reason: plan.classification.reason,
                subject: plan.classification.subject,
                allowed_outcomes:
                  plan.classification.allowed_outcomes,
                facts: plan.classification.facts
              }
            )
            callback_error = agent.send(
              :_deliver_stream_event,
              agent.send(:_phronomy_event_listener),
              StreamEvent.new(
                type: :recovery_resolution_required,
                payload: payload
              )
            )
            if callback_error
              raise agent.send(
                :_build_stream_callback_error,
                event_type: :recovery_resolution_required,
                callback_error: callback_error,
                result: payload
              )
            end
            agent.send(:_complete_result_task, command.completion, agent)
          when Phronomy::Agent::RecoveryRules::RESUMABLE
            continuation_started = true
            continue_resumable_on_event_loop(
              execution,
              completion: command.completion, material: plan.material
            )
          else
            raise Phronomy::Error,
              "unsupported Recovery installation disposition: #{plan.classification.disposition.inspect}"
          end
        rescue => caught
          # Once an external continuation may have been submitted, a failed
          # observer cannot establish that its worker or command never ran.
          rolled_back = begin
            !continuation_started && (!registry || registry.rollback_recovery_installation(
              agent, execution_id: execution.execution_id, owner_token: command.owner_token
            ))
          rescue
            false
          end
          if rolled_back
            command.completion.complete(RejectedInstallation.new(error: caught))
          else
            agent.send(:_fail_result_task, command.completion, caught)
          end
        end

        def standalone_approval?(execution)
          execution.status == :suspended && execution.phase.to_sym == :approval &&
            !agent.__execution_wiring[:phronomy_execution_participant] &&
            !execution.metadata["reservation"] && !execution.metadata["execution_extension"]
        end

        def cancelling_approval?(plan)
          standalone_approval?(plan.execution) &&
            (plan.material.cancellation_requested || plan.execution.metadata["cancellation_requested"])
        end

        def notify_restored_approval(execution, invocation)
          error = agent.send(:_deliver_stream_event, agent.send(:_phronomy_event_listener),
            StreamEvent.new(type: :approval_required, payload: {request: invocation.approval_request}.freeze))
          return unless error

          raise agent.send(:_build_stream_callback_error,
            event_type: :approval_required, callback_error: error,
            result: {execution_id: execution.execution_id, suspended: true})
        end

        def observe_recovery_execution(task, execution)
          Phronomy::Tracing::Automatic.observe_task(
            task,
            "agent.execution",
            usage: ->(value) { value.is_a?(Hash) ? value[:usage]&.to_h&.freeze : nil },
            agent_id: agent.agent_id,
            execution_id: execution.execution_id,
            mode: (
              execution.metadata[
                ExecutionMetadata::INVOCATION_MODE_KEY
              ] || "invoke"
            ).to_sym
          )
        end

        def continue_resumable_on_event_loop(
          execution,
          completion:, material:
        )
          # simplecov:disable
          environment = @environment
          main = agent.send(:execution_coordinator_for, agent.__execution_wiring)

          if framework_batch?(execution)
            internal = ExecutionCoordinator::FrameworkRecoveryTask.deferred(name: "framework-tool-recovery:#{execution.execution_id}")
            continue_recovery_on_event_loop(execution, internal, material: material)
            agent.send(:_complete_result_task, completion, agent)
            return
          end

          case execution.phase.to_sym
          when :preparing
            internal_task = Phronomy::AsyncResult.deferred(
              name: "agent-recovery-auto:#{execution.execution_id}"
            )
            observe_recovery_execution(internal_task, execution)
            main.deliver_on_event_loop(ExecutionCoordinator::RecoverPreparationCommand.new(
              coordinator: main,
              execution_id: execution.execution_id,
              expected_execution_revision: execution.execution_revision,
              result_task: internal_task,
              load_completion: completion
            ))
          when :resuming
            approved = execution.approval_request &&
              (
                execution.approval_request["approved"] ||
                execution.approval_request[:approved]
              )
            if approved
              raise Phronomy::ExecutionRehydrationRequiredError,
                "approved resuming execution requires Tool outcome resolution"
            end
            internal_task = Phronomy::AsyncResult.deferred(
              name: "agent-recovery-auto:#{execution.execution_id}"
            )
            observe_recovery_execution(internal_task, execution)
            state = environment.registry.agent_execution_state(execution.execution_id)
            main.deliver_on_event_loop(ExecutionCoordinator::ContinueRecoveredCommand.new(
              coordinator: main,
              execution_id: execution.execution_id,
              expected_execution_revision: execution.execution_revision,
              continuation: :approval_rejection,
              invocation: state.invocation,
              runtime_projection: state.runtime_projection,
              result_task: internal_task,
              error: nil
            ))
            agent.send(:_complete_result_task, completion, agent)
          when :recovery_tools_completed, :recovery_provider_completed, :recovery_resolved_failed
            internal_task = Phronomy::AsyncResult.deferred(name: "agent-recovery-auto:#{execution.execution_id}")
            continue_recovery_on_event_loop(execution, internal_task, material: material)
            agent.send(:_complete_result_task, completion, agent)
          else
            raise Phronomy::ExecutionRehydrationRequiredError,
              "no automatic continuation for #{execution.phase.inspect}"
          end
          # simplecov:enable
        end
      end
    end
  end
end
