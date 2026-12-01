# frozen_string_literal: true

module Phronomy
  # Process-local reference to one retained Workflow terminal operation.
  # Obtain this from a recovery error or pending_terminal_recovery; it is not
  # a serializable ticket. A designated StoppedTerminalCustody can accept a
  # verified terminal disposition after the original Runtime stops.
  # @api public
  class WorkflowTerminalRecovery
    # @return [String]
    # @api public
    attr_reader :workflow_instance_id, :recovery_id

    # @api private
    def initialize(operation)
      @operation = operation
      @workflow_instance_id = operation.workflow_instance_id.dup.freeze
      @recovery_id = operation.recovery_id.dup.freeze
      freeze
    end
    private_class_method :new

    # Designate a fresh in-process recipient for a stopped terminal disposition.
    # Retain the returned recipient before calling its blocking reconcile method.
    # @return [Phronomy::StoppedTerminalCustody] the designated recipient
    # @api public
    def new_stopped_recipient
      unless @operation.is_a?(WorkflowTerminalOperation) && @operation.recovery.equal?(self)
        raise ArgumentError, "recovery is not the exact original terminal capability"
      end
      Phronomy::StoppedTerminalCustody.send(:new, @operation)
    end

    private

    attr_reader :operation
  end
end
