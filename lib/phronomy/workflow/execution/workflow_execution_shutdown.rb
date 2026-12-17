# frozen_string_literal: true

module Phronomy
  # An execution with retained terminal authority closes without retirement.
  # Notify task owners outside the record transaction.
  # @api private
  module WorkflowExecutionShutdown
    def self.call(registry, error)
      executions, operations = registry.take_shutdown_records
      failure = error || Phronomy::RuntimeShutdownError.new("Runtime stopped Workflow task execution")
      operations.each { |operation| operation.shutdown(failure) }
      executions.each do |execution|
        if operations.any? { |operation| operation.owner_token.equal?(execution.owner_token) }
          execution.close
        else
          execution.retire(failure)
        end
      end
    end
  end
end
