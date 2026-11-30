# frozen_string_literal: true

module Phronomy
  module Agent
    # Process-local reference to one retained Agent final-or-wait save.
    # Its recovery lifetime is distinct from the Agent execution lifetime.
    # Obtain it from a recovery error or pending_outcome_recovery. It neither
    # transfers ownership nor selects a replacement Runtime or Store.
    # @api public
    class OutcomeRecovery
      # Diagnostic identities; possession of their strings is not authority.
      # @api public
      attr_reader :agent_id, :execution_id, :recovery_id, :expected_execution_revision

      # The retained native save awaits an independently established plain text result.
      # @return [Boolean]
      # @api public
      def output_text_required? = @operation.output_text_required?

      # @api private
      def initialize(operation)
        @operation = operation
        @agent_id = operation.agent_id.to_s.dup.freeze
        @execution_id = operation.execution_id.to_s.dup.freeze
        @expected_execution_revision = operation.expected_execution_revision
        @recovery_id = operation.recovery_id.to_s.dup.freeze
        freeze
      end
      private_class_method :new

      private

      attr_reader :operation
    end
  end
end
