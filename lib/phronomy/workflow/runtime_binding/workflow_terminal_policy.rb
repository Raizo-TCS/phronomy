# frozen_string_literal: true

module Phronomy
  # Translates classified Workflow outcomes into shared FSM terminal decisions.
  # The session owns pending state; Runner owns persistence and reconciliation.
  # @api private
  class WorkflowTerminalPolicy
    include Phronomy::ManagedObject

    def initialize(persist:)
      @persist = persist
    end

    def start(terminal_type:, context:, event_sink:)
      @operation = @persist.call(terminal_type: terminal_type, context: context, event_sink: event_sink)
    end

    def retirement_refused(error)
      @operation.fail_original(error) if @operation.is_a?(Phronomy::WorkflowTerminalOperation)
    end

    def handles?(event)
      event.type == :workflow_terminal_persistence_result
    end

    def decision_for(event)
      result = event.payload
      @operation.accept_terminal_result(result) if @operation.is_a?(Phronomy::WorkflowTerminalOperation)
      case result.outcome
      when :success
        Phronomy::TerminalDecision.new(action: :complete, error: nil)
      when :known_failure
        Phronomy::TerminalDecision.new(
          action: :fail,
          error: result.error || Phronomy::Error.new("Workflow terminal persistence failed")
        )
      when :outcome_unknown
        Phronomy::TerminalDecision.new(action: :retire, error: result.error)
      else
        raise Phronomy::Error,
          "unknown Workflow terminal persistence outcome: #{result.outcome.inspect}"
      end
    end
  end
end
