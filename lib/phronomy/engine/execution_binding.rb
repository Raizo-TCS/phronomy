# frozen_string_literal: true

module Phronomy
  # Implements the Execution submission and timer contracts for a selected
  # Runtime. Pools remain lazy and are resolved when work is submitted.
  # @api private
  class ExecutionBinding
    ON_FULL = {wait: :wait, immediate: :raise, wait_up_to: :timeout}.freeze

    def initialize(runtime:, pool_provider: nil)
      @runtime = runtime
      @pool_provider = pool_provider || -> { @runtime.offload }
    end

    def supports_submission_rejection? = true

    def submit(admission: :wait, admission_timeout: nil, timeout: nil,
      cancellation_token: nil, on_rejected: nil, &operation)
      options = {on_full: ON_FULL.fetch(admission)}
      options[:full_timeout] = admission_timeout unless admission_timeout.nil?
      options[:timeout] = timeout unless timeout.nil?
      options[:cancellation_token] = cancellation_token unless cancellation_token.nil?
      options[:on_rejected] = on_rejected if on_rejected
      @pool_provider.call.submit(**options, &operation)
    end

    def after(seconds, &callback)
      timer = @runtime.timer_queue
      timer.schedule(seconds: seconds, &callback)
      -> { timer.cancel(callback) }
    end
  end
end
