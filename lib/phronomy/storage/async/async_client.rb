# frozen_string_literal: true

module Phronomy
  module Storage
    # Asynchronous execution of a synchronous raw storage backend.
    #
    # A transaction opens, runs and closes on one worker. Return values rather
    # than transaction views: a bound view is closed when the block finishes.
    # Timeout includes queue wait. Timeout/cancellation settles AsyncResult but
    # does not interrupt running I/O or guarantee rollback of a started write.
    # Construction starts no Runtime; the default pool is resolved per operation.
    # An explicitly injected pool remains owned by its caller.
    #
    # @api public
    class AsyncClient
      # @param backend [Storage::Backend] synchronous raw SPI 2 backend
      # @param pool [Concurrency::OffloadPool, nil] optional execution pool
      # @api public
      def initialize(backend:, pool: nil)
        Backend.validate_capabilities!(backend)
        @backend = backend
        @pool = pool
      end

      # Executes the entire transaction on one worker without waiting for queue
      # capacity. Explicit nested backend transactions retain savepoint semantics.
      #
      # @param cancellation_token [Concurrency::CancellationToken, nil]
      # @param timeout [Numeric, nil] operation-wide submit timeout
      # @yieldparam view [Storage::View] view valid only within this transaction
      # @return [Phronomy::AsyncResult] the pool's original completion handle
      # @api public
      def transaction_async(cancellation_token: nil, timeout: nil, &operation)
        raise ArgumentError, "transaction_async requires a block" unless operation

        submit(timeout: timeout, cancellation_token: cancellation_token) do
          @backend.transaction(&operation)
        end
      end

      private

      def submit(timeout:, cancellation_token:, &operation)
        if @pool
          @pool.submit(timeout: timeout, cancellation_token: cancellation_token,
            on_full: :raise, &operation)
        else
          Phronomy::Execution.submit(admission: :immediate, timeout: timeout,
            cancellation_token: cancellation_token, &operation)
        end
      end
    end
  end
end
