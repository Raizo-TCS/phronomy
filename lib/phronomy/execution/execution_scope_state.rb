# frozen_string_literal: true

module Phronomy
  # A scope gate shared by observations and framework operations. The same
  # collector lock arbitrates admission and completion; no Execution is held.
  # @api private
  class ExecutionScopeState
    attr_reader :token

    def count = @collector.size

    def record(positions, source)
      @collector.record(positions, source)
    end

    def close
      @collector.close
    end

    # A derived context joins this scope without exposing its private gate.
    def bind(context)
      context.__bind_execution(self)
    end

    def observe(source_result)
      unless source_result.is_a?(AsyncResult)
        raise TypeError, "source_result must be a Phronomy::AsyncResult"
      end
      observed = AsyncResult.deferred(name: "execution-observation").__bind_execution(self)
      subscriptions = Concurrency::Subscriptions.new
      subscriptions.result(observed) { subscriptions.close }
      unless __open?
        observed.cancel!(__cancellation_error)
        return observed
      end
      subscriptions.result(source_result) do
        status, value, error = source_result.__snapshot
        if !__open? && status == :completed
          observed.cancel!(__cancellation_error)
        elsif status == :completed
          observed.complete(value)
        elsif status == :cancelled
          observed.cancel!(error)
        else
          observed.fail(error)
        end
      end
      subscriptions.cancellation(__cancellation_token) { observed.cancel!(__cancellation_error) }
      observed
    end

    def initialize(count:)
      @collector = Concurrency::ResultCollector.new(count)
      @token = Concurrency::CancellationToken.new
      @error_mutex = Mutex.new
      @error = CancellationError.new("Execution scope is closed")
    end

    def __while_open(&block)
      @collector.while_open(&block)
    end

    def __open?
      @collector.open?
    end

    def __cancellation_token
      @token
    end

    def __cancellation_error
      @error_mutex.synchronize { @error }
    end

    def cancel(error)
      @error_mutex.synchronize { @error = error }
      @token.cancel!
    end
  end
end
