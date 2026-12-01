# frozen_string_literal: true

module Phronomy
  module Agent
    # Actual-terminal specialization of the shared retained outcome mechanism.
    # Existing terminal capabilities never expose coordination or approval waits.
    # @api private
    class TerminalRecoveryOperation < OutcomeRecoveryOperation
      include Phronomy::StoppedTerminalCustody::Source

      def observe(kind = :reconcile)
        receipt = @mutex.synchronize { @stopped_receipt }
        return super unless receipt
        Phronomy::TaskResult.completed(TerminalRecoveryResult.new(recovery: recovery, outcome: receipt.outcome,
          application_state: :pending, ownership_state: :transferred, revision: receipt.revision,
          execution: receipt.value, submission_state: :admitted))
      end

      def recovery_kind = :terminal

      private

      def read_stopped_terminal(retry_save:)
        evidence, store, failure = @mutex.synchronize { [@evidence, @persistence, @original_error] }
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
        unless proof.disposition == :committed
          raise(proof.read_error || Phronomy::Error.new("original Agent terminal post-state is unconfirmed"))
        end
        Phronomy::StoppedTerminalCustody::Receipt.new(recovery_id: recovery_id, outcome: :confirmed_post,
          revision: evidence.outcome.execution.execution_revision, value: observation, error: nil)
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
