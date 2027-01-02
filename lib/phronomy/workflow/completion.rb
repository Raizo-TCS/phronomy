# frozen_string_literal: true

module Phronomy
  class Workflow
    # Workflow definition contract shared with its execution runner.
    # @api private
    module Completion
      # Transition destination in the DSL and phase exposed in results and snapshots.
      FINISH = :__finish__
      FINISHED_PHASE = :__end__
    end
  end
end
