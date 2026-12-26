# frozen_string_literal: true

module Phronomy
  module Agent
    # Retain recoverable operations and settle their original observers only
    # after the record transaction has released its lock.
    # @api private
    module ExecutionShutdown
      module_function

      def call(registry, error)
        pending, retained = registry.take_shutdown_records
        failure = error || Phronomy::ExecutionRehydrationRequiredError.new(
          "Runtime terminated while Agent execution remained nonterminal; " \
          "process-local AsyncResult handles are not rehydrated"
        )
        retained.each do |operation|
          waiters = pending.delete(operation.execution_id)
          operation.retain_original_waiters(Array(waiters))
          diagnostic = operation.shutdown(failure)
          fail_shutdown_waiters(waiters,
            diagnostic.is_a?(Exception) ? diagnostic : failure)
        end
        pending.each_value { |waiters| fail_shutdown_waiters(waiters, failure) }
      end

      def fail_shutdown_waiters(waiters, error)
        Array(waiters).each { |waiter| waiter.fail(error) }
      end
    end
  end
end
