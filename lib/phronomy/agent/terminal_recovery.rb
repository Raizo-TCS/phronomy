# frozen_string_literal: true

module Phronomy
  module Agent
    # Process-local reference to one retained Agent terminal operation.
    # Obtain it from a recovery error or pending_terminal_recovery. It neither
    # selects a replacement Runtime nor changes Store. A designated
    # StoppedTerminalCustody can accept a verified standalone terminal fact.
    # @api public
    class TerminalRecovery
      # Diagnostic identities; possession of their strings is not authority.
      # @api public
      attr_reader :agent_id, :execution_id, :recovery_id

      # @api private
      def initialize(operation)
        @operation = operation
        @agent_id = operation.agent_id.to_s.dup.freeze
        @execution_id = operation.execution_id.to_s.dup.freeze
        @recovery_id = operation.recovery_id.to_s.dup.freeze
        freeze
      end
      private_class_method :new

      # Designate a fresh in-process recipient for a stopped terminal disposition.
      # Retain the returned recipient before calling its blocking reconcile method.
      # @return [Phronomy::StoppedTerminalCustody] the designated recipient
      # @api public
      def new_stopped_recipient
        unless @operation.is_a?(TerminalRecoveryOperation) && @operation.recovery.equal?(self)
          raise ArgumentError, "recovery is not the exact original terminal capability"
        end
        Phronomy::StoppedTerminalCustody.send(:new, @operation)
      end

      private

      attr_reader :operation
    end
  end
end
