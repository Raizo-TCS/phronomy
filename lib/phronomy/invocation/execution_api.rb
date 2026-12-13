# frozen_string_literal: true

require_relative "../execution/execution"

module Phronomy
  # Public entry points preserve the caller's concrete context. The collector
  # only derives controls and never selects the policies carried with them.
  class Execution
    # @return [InvocationContext] this execution's explicit operation context
    # @api public
    attr_reader :invocation_context

    # @param inputs [Array] shallowly snapshotted JOB inputs
    # @param timeout [Numeric, nil] whole-execution deadline in seconds
    # @param cancellation_token [Concurrency::CancellationToken, nil]
    # @param invocation_context [InvocationContext, nil] existing information/controls
    # @yield [input, execution] starts one JOB and returns its final TaskResult
    # Starts the same execution once and waits when blocking is permitted.
    # @return [Array<TaskResult::Outcome>]
    # @see run_async
    # @api public
    def self.run(inputs, timeout: nil, cancellation_token: nil,
      invocation_context: nil, max_concurrency: nil, &block)
      WaitPolicy.check!(:execution_run)
      run_async(inputs, timeout: timeout, cancellation_token: cancellation_token,
        invocation_context: invocation_context, max_concurrency: max_concurrency, &block).wait_result
    end

    # Starts bounded fan-out without exposing collector or child bindings.
    # @param max_concurrency [Integer, nil] maximum concurrently admitted JOBs
    # @return [TaskResult<Array<TaskResult::Outcome>>]
    # @api public
    def self.run_async(inputs, timeout: nil, cancellation_token: nil,
      invocation_context: nil, max_concurrency: nil, &block)
      raise TypeError, "inputs must be an Array" unless inputs.is_a?(Array)
      raise ArgumentError, "Execution.run_async requires a block" unless block
      if !cancellation_token.nil? && !cancellation_token.is_a?(Concurrency::CancellationToken)
        raise TypeError, "cancellation_token must be a Phronomy::Concurrency::CancellationToken or nil"
      end
      InvocationControls.validate_context!(invocation_context)
      unless timeout.nil?
        raise TypeError, "timeout must be Numeric or nil" unless timeout.is_a?(Numeric)
        if timeout.is_a?(Complex) || !timeout.finite? || !timeout.to_f.finite?
          raise ArgumentError, "timeout must be a finite real number"
        end
      end
      if !max_concurrency.nil? && !(max_concurrency.is_a?(Integer) && max_concurrency.positive?)
        raise ArgumentError, "max_concurrency must be a positive Integer"
      end
      new(inputs.dup, timeout: timeout, cancellation_token: cancellation_token,
        invocation_context: invocation_context || InvocationContext.new, concurrency_limit: max_concurrency,
        &block).send(:start)
    end

    # Starts one child with this execution's controls and the child's explicit
    # context. Subscriptions live until the child settles, including start errors.
    # A child-specific context keeps its own controls; the supplied token adds
    # this execution's cancellation without mutating either original token.
    # @api private
    def start_child(invocation_context: nil, cancellation_token: nil, parent_task_id: nil)
      controls = InvocationControls.new(invocation_context: @invocation_context,
        cancellation_token: cancellation_token)
      controls.check_start!
      child_context = invocation_context || @invocation_context.merge(parent_task_id: parent_task_id)
      result = yield child_context, controls.token
      controls.track(result)
    rescue
      controls&.close
      raise
    end
  end
end
