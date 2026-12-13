# frozen_string_literal: true

module Phronomy
  module Agent
    # Actual-terminal specialization of the shared retained outcome mechanism.
    # Existing terminal capabilities never expose coordination or approval waits.
    # @api private
    class TerminalRecoveryOperation < OutcomeRecoveryOperation
      def recovery_kind = :terminal

      private

      def read_stopped_terminal(retry_save:)
        evidence, store, failure = stopped_read_context
        observation = evidence&.outcome&.execution_observation
        unless observation&.terminal? && !observation.reservation && !@command.wiring[:phronomy_execution_participant]
          raise Phronomy::Error, "stopped Agent transfer requires complete standalone terminal evidence"
        end
        proof = if retry_save
          @registry.verify_stopped_terminal_transfer!(self)
          evidence.retry(persistence: store, original_error: failure)
        else
          evidence.reconcile(persistence: store, original_error: failure)
        end
        stopped_terminal_receipt_fields(evidence, proof)
      end

      def recovery_class = TerminalRecovery
      def recovery_result_class = TerminalRecoveryResult
      def recovery_error_class = TerminalRecoveryError
      def receipt_details(_saved_outcome, _approval_request) = {}

      def apply_to_owner(coordinator, outcome)
        coordinator.send(:apply_retained_terminal_on_event_loop, self, outcome)
      end
    end
  end
end
