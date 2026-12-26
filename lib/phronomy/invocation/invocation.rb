# frozen_string_literal: true

module Phronomy
  # Starts application work and carries the context shared by its operations.
  # An array requests ordered outcomes, including when it contains just one item.
  # @api public
  class Invocation
    UNSPECIFIED = Object.new.freeze
    private_constant :UNSPECIFIED

    # @return [InvocationContext] controls and policies for this invocation
    # @api public
    attr_reader :context

    # Run synchronous work and wait for its value or ordered outcomes.
    # @api public
    def self.run(*args, **options, &block)
      WaitPolicy.check!("Synchronous execution")
      run_async(*args, **options, &block).wait_result
    end

    # Start asynchronous operations and wait for their final results.
    # @api public
    def self.compose(*args, **options, &block)
      WaitPolicy.check!("Synchronous composition")
      compose_async(*args, **options, &block).wait_result
    end

    # Submit synchronous blocks without waiting for capacity or completion.
    # @return [AsyncResult] one value or an array of Execution::Outcome
    # @api public
    def self.run_async(items = UNSPECIFIED, max_concurrency: UNSPECIFIED,
      timeout: nil, cancellation_token: nil, invocation_context: nil, &block)
      plan = Plan.new(items, max_concurrency, timeout, cancellation_token, &block)
      if plan.single?
        return submit_one(invocation_context, cancellation_token, timeout, &block)
      end

      start(plan, invocation_context, cancellation_token, timeout) do |index, invocation, backend|
        Execution.submit_blocking(backend: backend, context: invocation.context) { value!(plan.run(index)) }
      end
    end

    # Each starter must promptly return its final AsyncResult without waiting.
    # @return [AsyncResult] one value or an array of Execution::Outcome
    # @api public
    def self.compose_async(items = UNSPECIFIED, max_concurrency: UNSPECIFIED,
      timeout: nil, cancellation_token: nil, invocation_context: nil, &block)
      plan = Plan.new(items, max_concurrency, timeout, cancellation_token, &block)
      result = start(plan, invocation_context, cancellation_token, timeout) do |index, invocation|
        plan.compose(index, invocation)
      end
      plan.single? ? unwrap(result) : result
    end

    class << self
      private

      def submit_one(context, token, timeout, &block)
        InvocationControls.validate_context!(context)
        Execution.submit_blocking(context: context, cancellation_token: token, timeout: timeout) do
          value!(block.call)
        end
      rescue => error
        AsyncResult.failed(error, name: "submission-failed")
      end

      def value!(value)
        if value.is_a?(AsyncResult)
          raise TypeError, "run expects a synchronous value. Use compose or compose_async to return an AsyncResult"
        end
        value
      end

      def start(plan, parent, token, timeout, &starter)
        InvocationControls.validate_context!(parent)
        deadline = Concurrency::Deadline.in(timeout) if timeout
        new(parent || InvocationContext.new, plan.count).start(plan.limit, deadline, token, &starter)
      end

      def unwrap(batch)
        result = AsyncResult.deferred(name: "compose")
        batch.on_complete do
          status, outcomes, error = batch.__snapshot
          if status == :completed
            outcome = outcomes.fetch(0)
            status, value, error = outcome.status, outcome.value, outcome.error
          end
          case status
          when :completed then result.complete(value)
          when :cancelled then result.cancel!(error)
          else result.fail(error)
          end
        end
        result
      end
    end

    # Normalize and validate the entire input before acquiring any resources.
    class Plan
      attr_reader :limit, :count

      def initialize(items, limit, timeout, token, &block)
        @block = block
        if items.equal?(UNSPECIFIED)
          raise ArgumentError, "Single execution requires a block" unless block
          raise ArgumentError, "max_concurrency requires an array" unless limit.equal?(UNSPECIFIED)
          @limit = @count = 1
        else
          raise TypeError, "items must be an Array" unless items.is_a?(Array)
          @items = items.dup.freeze
          @count = @items.size
          @limit = limit unless limit.equal?(UNSPECIFIED)
          validate_items!
        end
        validate_controls!(timeout, token)
      end

      def single? = @items.nil?

      def run(index)
        item = @items.fetch(index)
        @block ? @block.call(item) : item.call
      end

      def compose(index, invocation)
        return @block.call(invocation) if single?
        item = @items.fetch(index)
        @block ? @block.call(item, invocation) : item.call(invocation)
      end

      private

      def validate_items!
        if !@limit.nil? && !(@limit.is_a?(Integer) && @limit.positive?)
          raise ArgumentError, "max_concurrency must be a positive Integer"
        end
        return if @block

        @items.each_with_index do |job, index|
          raise TypeError, "items[#{index}] must be a Proc" unless job.is_a?(Proc)
        end
      end

      def validate_controls!(timeout, token)
        unless token.nil? || token.is_a?(Concurrency::CancellationToken)
          raise TypeError, "cancellation_token must be a Phronomy::Concurrency::CancellationToken or nil"
        end
        return if timeout.nil?
        raise TypeError, "timeout must be Numeric or nil" unless timeout.is_a?(Numeric)
        if timeout.is_a?(Complex) || !timeout.finite? || !timeout.to_f.finite?
          raise ArgumentError, "timeout must be a finite real number"
        end
      end
    end
    private_constant :Plan

    def initialize(parent, count)
      @parent = parent
      @scope = ExecutionScopeState.new(count: count)
      @context = @scope.bind(parent.merge(cancellation_token: @scope.token))
    end
    private_class_method :new

    # @api private
    def start(limit, deadline, token, &starter)
      runner = InvocationRunner.current
      backend = runner.backend
      @timers = backend
      controls = InvocationControls.new(context: @parent, cancellation_token: token, timers: backend)
      result = runner.start(scope: @scope, max_concurrency: limit,
        deadline: deadline, cancellation_token: controls.token) { |index| starter.call(index, self, backend) }
      # An application can keep this object after composition has ended.
      result.on_complete { @timers = nil }
      controls.track(result)
    rescue => error
      @timers = nil
      controls&.close
      @scope.close
      AsyncResult.failed(error, name: "start-failed")
    end

    # A scoped observation copy. The source, its controls and its physical work
    # keep their original ownership. Bind before adding this run's map/flat_map.
    # @param source_result [AsyncResult]
    # @return [AsyncResult] a distinct scoped observation result
    # @raise [TypeError] for a non-AsyncResult source
    # @api public
    def observe(source_result)
      @scope.observe(source_result)
    end

    # Starts one child with this execution's controls and the child's explicit
    # context. Subscriptions live until the child settles, including start errors.
    # A child-specific context keeps its own controls; the supplied token adds
    # this execution's cancellation without mutating either original token.
    # @api private
    def start_child(invocation_context: nil, cancellation_token: nil, parent_task_id: nil)
      controls = InvocationControls.new(context: @context,
        cancellation_token: cancellation_token, timers: @timers)
      controls.check_start!
      child_context = invocation_context || @context.merge(parent_task_id: parent_task_id)
      result = yield child_context, controls.token
      controls.track(result)
    rescue
      controls&.close
      raise
    end
  end
end
