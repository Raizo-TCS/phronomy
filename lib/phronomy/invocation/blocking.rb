# frozen_string_literal: true

module Phronomy
  # Public adapter for synchronous application I/O or computation.
  # Use it for synchronous work that can run independently of its caller.
  module Blocking
    # Submits synchronous application work to the configured default destination.
    # Admission never waits for capacity. Admission StandardError failures
    # become failed results; accepted work retains its original TaskResult.
    # A timeout or cancellation can settle the result before the block exits.
    # The block must not wait for another Agent, Workflow, or TaskResult.
    # @param timeout [Numeric, nil] operation deadline, including queue time
    # @param cancellation_token [Phronomy::Concurrency::CancellationToken, nil]
    # @param invocation_context [Phronomy::InvocationContext, nil] explicit context/scope
    # @yield synchronous application work
    # @return [Phronomy::TaskResult] original accepted TaskResult or failed admission TaskResult
    # @raise [ArgumentError] if no block is supplied
    # @api public
    def self.call_async(timeout: nil, cancellation_token: nil, invocation_context: nil, &block)
      raise ArgumentError, "Blocking.call_async requires a block" unless block

      begin
        unless invocation_context.nil?
          binding = InvocationControls.new(invocation_context: invocation_context,
            cancellation_token: cancellation_token)
        end
        result = Phronomy::Execution.submit(
          admission: :immediate,
          timeout: timeout,
          cancellation_token: binding ? binding.token : cancellation_token,
          &block
        )
        binding ? binding.bind(result) : result
      rescue => error
        result = Phronomy::TaskResult.failed(error, name: "blocking-admission-failed")
        binding ? binding.bind(result) : result
      end
    end
  end
end
