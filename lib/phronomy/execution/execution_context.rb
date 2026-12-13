# frozen_string_literal: true

module Phronomy
  # Controls shared by an operation and its descendants. The including value
  # supplies merge so a derived copy keeps any additional caller-owned fields.
  # @api private
  module ExecutionContext
    attr_reader :task_id, :parent_task_id, :cancellation_token, :deadline

    def initialize(task_id:, parent_task_id:, cancellation_token:, deadline:)
      @task_id = task_id
      @parent_task_id = parent_task_id
      @cancellation_token = cancellation_token
      @deadline = deadline
    end

    def __bind_execution(execution)
      @execution_scope = execution
      self
    end

    def __execution_scope
      @execution_scope
    end

    private

    def inherit_scope(copy)
      copy.__bind_execution(@execution_scope)
    end
  end
end
