# frozen_string_literal: true

module Phronomy
  # Workflow-owned segment admission, live targets and terminal ownership.
  # @api private
  class WorkflowExecutionRegistry
    # Workflow-owned process-local Workflow execution-segment admission. The
    # owner token is a Runtime coordination capability, not a domain identity or
    # routing identity. fsm_session_id is bound only after durable load/hydration
    # completes and a concrete FSMSession has been constructed.
    WorkflowAdmission = Data.define(
      :workflow_instance_id, :owner_token, :fsm_session_id, :state
    )
    private_constant :WorkflowAdmission

    def initialize(synchronize:, admit:, assert_owner:)
      @synchronize, @admit, @assert_owner = synchronize, admit, assert_owner
      @workflow_admissions = {}
      @task_executions = {}
      @terminal_operations = {}
      @draining = false
    end

    def idle_locked?
      !workflow_admission_transition_in_progress_locked?
    end

    def adopt_retirement(fsm_session_id, retirement)
      assert_serial_owner!
      operation = synchronize do
        @terminal_operations.values.find { |item| item.fsm_session_id == fsm_session_id }
      end
      return nil unless operation && owns_terminal_operation?(operation)
      return nil unless operation.adopt_retirement(fsm_session_id, retirement)
      mark_workflow_recovery_required_for_session(fsm_session_id)
      retirement.acceptance
    end

    def acknowledge_retained_retirement(fsm_session_id, retirement)
      assert_serial_owner!
      operation = synchronize do
        candidate = @terminal_operations.values.find { |item| item.fsm_session_id == fsm_session_id }
        admission = @workflow_admissions[candidate.workflow_instance_id] if candidate
        candidate if admission&.state == :recovery_required && admission.owner_token.equal?(candidate.owner_token)
      end
      operation&.acknowledge_retained_retirement(retirement)
    end

    def retain_terminal_operation(operation)
      assert_serial_owner!
      synchronize do
        admission = @workflow_admissions[operation.workflow_instance_id]
        unless admission&.owner_token&.equal?(operation.owner_token) &&
            !@terminal_operations.key?(operation.owner_token)
          raise Phronomy::Error, "Workflow terminal operation has no unique owner"
        end
        @terminal_operations[operation.owner_token] = operation
      end
    end

    def terminal_operation(owner_token)
      synchronize { @terminal_operations[owner_token] }
    end

    def owns_terminal_operation?(operation)
      synchronize do
        @terminal_operations[operation.owner_token].equal?(operation) &&
          @workflow_admissions[operation.workflow_instance_id]&.owner_token&.equal?(operation.owner_token)
      end
    end

    def pending_terminal_recovery(workflow_instance_id, runner_identity:)
      operation = synchronize do
        owner = @workflow_admissions[workflow_instance_id]&.owner_token
        @terminal_operations[owner]
      end
      operation.recovery if operation&.belongs_to?(runner_identity) && operation.pending?
    end

    def stopped_cleanup_ready_locked?
      !@discarded_stopped_custody && @workflow_admissions.empty? && @task_executions.empty? && @terminal_operations.empty?
    end

    def shutdown_cleanup_ready?
      synchronize { @draining && stopped_cleanup_ready_locked? }
    end

    def stopped_terminal_owner_locked(session_id)
      admission = @workflow_admissions.values.find { |item| item.fsm_session_id == session_id }
      if admission&.state == :persisting_terminal
        operation = @terminal_operations[admission.owner_token]
        operation if operation && operation.fsm_session_id == session_id &&
          operation.workflow_instance_id == admission.workflow_instance_id
      end
    end

    # Called with the original session and record lock held throughout transfer.
    def transfer_stopped_terminal_locked(operation, stopped_session)
      admission = @workflow_admissions[operation.workflow_instance_id]
      retained = stopped_session ? admission&.state == :persisting_terminal && admission.fsm_session_id == operation.fsm_session_id :
        admission&.state == :recovery_required && operation.retirement_confirmed?
      unless retained && admission.owner_token.equal?(operation.owner_token) &&
          @terminal_operations[operation.owner_token].equal?(operation) && !@task_executions.key?(operation.owner_token)
        raise Phronomy::Error, "original Workflow terminal authority is missing or busy"
      end
      yield
      @terminal_operations.delete(operation.owner_token)
      @workflow_admissions.delete(operation.workflow_instance_id)
    end

    def take_shutdown_records
      synchronize do
        @discarded_stopped_custody ||= (@workflow_admissions.values.map(&:owner_token) | @task_executions.keys)
          .any? { |token| !@terminal_operations.key?(token) }
        @workflow_admissions.delete_if { |_key, admission| !@terminal_operations.key?(admission.owner_token) }
        values = @task_executions.values
        @task_executions.clear
        [values, @terminal_operations.values.dup]
      end
    end

    def begin_draining
      synchronize do
        next false if @draining
        @draining = true
      end
    end

    def draining?
      synchronize { @draining }
    end

    def bind_task_execution(execution)
      assert_serial_owner!
      synchronize { @task_executions[execution.owner_token] = execution }
    end

    def task_executions
      synchronize { @task_executions.values.dup }
    end

    def task_execution_for(reception)
      synchronize { @task_executions[reception.owner_token] }
    end

    # Reserves one logical Workflow execution segment before durable load or
    # hydration. The owner token is independent from any later FSMSession id.
    # @api private
    def admit_workflow(workflow_instance_id, owner_token:)
      assert_serial_owner!
      key = workflow_instance_id.to_s
      raise ArgumentError, "workflow_instance_id must not be empty" if key.empty?
      raise ArgumentError, "owner_token is required" unless owner_token

      admit do
        if @workflow_admissions.key?(key)
          raise Phronomy::Error,
            "Workflow instance #{key.inspect} already has a live execution segment"
        end
        @workflow_admissions[key] = WorkflowAdmission.new(
          workflow_instance_id: key.freeze,
          owner_token: owner_token,
          fsm_session_id: nil,
          state: :admitting
        )
      end
      true
    end

    # Binds the concrete routing identity after admission and durable hydration.
    # @api private
    def bind_workflow_session(workflow_instance_id, owner_token:, fsm_session_id:)
      assert_serial_owner!
      key = workflow_instance_id.to_s
      fsm_key = fsm_session_id.to_s
      raise ArgumentError, "fsm_session_id must not be empty" if fsm_key.empty?

      synchronize do
        current = @workflow_admissions.fetch(key) do
          raise Phronomy::Error, "Workflow instance #{key.inspect} has no Runtime admission"
        end
        unless current.owner_token.equal?(owner_token) && current.fsm_session_id.nil?
          raise Phronomy::Error, "stale Workflow admission bind for #{key.inspect}"
        end
        @workflow_admissions[key] = WorkflowAdmission.new(
          workflow_instance_id: current.workflow_instance_id,
          owner_token: current.owner_token,
          fsm_session_id: fsm_key.freeze,
          state: :executing
        )
      end
      true
    end

    # @api private
    def mark_workflow_admission(workflow_instance_id, owner_token:, state:)
      assert_serial_owner!
      key = workflow_instance_id.to_s
      next_state = state.to_sym
      unless %i[executing persisting_terminal recovery_required].include?(next_state)
        raise ArgumentError, "unsupported Workflow admission state: #{next_state.inspect}"
      end

      synchronize do
        current = @workflow_admissions.fetch(key) do
          raise Phronomy::Error, "Workflow instance #{key.inspect} has no Runtime admission"
        end
        unless current.owner_token.equal?(owner_token)
          raise Phronomy::Error, "stale Workflow admission update for #{key.inspect}"
        end
        @workflow_admissions[key] = WorkflowAdmission.new(
          workflow_instance_id: current.workflow_instance_id,
          owner_token: current.owner_token,
          fsm_session_id: current.fsm_session_id,
          state: next_state
        )
      end
      true
    end

    # Owner-aware release. A competing or stale attempt cannot release the
    # current Workflow execution segment.
    # @api private
    def release_workflow(workflow_instance_id, owner_token:)
      assert_serial_owner!
      key = workflow_instance_id.to_s
      execution = nil
      operation = nil
      released = synchronize do
        current = @workflow_admissions[key]
        next false unless current&.owner_token&.equal?(owner_token)
        operation = @terminal_operations[owner_token]
        next false if operation && !operation.release_permitted?

        @workflow_admissions.delete(key)
        @terminal_operations.delete(owner_token)
        execution = @task_executions.delete(owner_token)
        true
      end
      operation&.released if released
      execution&.close
      released
    end

    # Read-only diagnostics used by internal tests and routing assertions.
    def workflow_admission_owner(workflow_instance_id)
      synchronize do
        @workflow_admissions[workflow_instance_id.to_s]&.owner_token
      end
    end

    def workflow_admission_fsm_session_id(workflow_instance_id)
      synchronize do
        @workflow_admissions[workflow_instance_id.to_s]&.fsm_session_id
      end
    end

    def workflow_admission_state(workflow_instance_id)
      synchronize do
        @workflow_admissions[workflow_instance_id.to_s]&.state
      end
    end

    # Lookup and enqueue share a single lock. Never reacquire it here.
    def signal_target_locked(workflow_instance_id)
      admission = @workflow_admissions[workflow_instance_id.to_s]
      admission.fsm_session_id if admission&.state == :executing
    end

    private

    def synchronize(&block) = @synchronize.call(&block)
    def admit(&block) = @admit.call(&block)
    def assert_serial_owner! = @assert_owner.call

    def mark_workflow_recovery_required_for_session(fsm_session_id)
      synchronize do
        key, admission = @workflow_admissions.find do |_workflow_instance_id, candidate|
          candidate.fsm_session_id == fsm_session_id.to_s
        end
        return false unless admission

        @workflow_admissions[key] = WorkflowAdmission.new(
          workflow_instance_id: admission.workflow_instance_id,
          owner_token: admission.owner_token,
          fsm_session_id: nil,
          state: :recovery_required
        )
      end
      true
    end

    def workflow_admission_transition_in_progress_locked?
      !@workflow_admissions.empty?
    end
  end
end
