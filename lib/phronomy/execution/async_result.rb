# frozen_string_literal: true

require_relative "../common/managed_object"
require_relative "execution_notifications"
require_relative "execution"
require_relative "wait_policy"
require_relative "concurrency/result_collector"

module Phronomy
  # A thread-free asynchronous completion handle.
  #
  # AsyncResult represents completion, failure, cancellation, callbacks, and
  # synchronous observation of work started by its owner.
  #
  # Framework components own AsyncResult settlement. Application code should observe an
  # AsyncResult through {#wait_result}, {#on_complete}, {#map}, and state readers rather
  # than calling {#complete}, {#fail}, or {#cancel!}. Operation-wide cancellation
  # is supplied through the CancellationToken accepted by the API that created
  # the AsyncResult.
  class AsyncResult
    include Phronomy::ManagedObject

    STATES = %i[pending completed failed cancelled].freeze
    TERMINAL_STATES = %i[completed failed cancelled].freeze
    private_constant :TERMINAL_STATES

    # Observe already-created results without taking ownership of their work.
    # Invalid inputs are rejected before any completion subscription is added.
    # @param results [Array<AsyncResult>]
    # @return [AsyncResult<Array<Execution::Outcome>>]
    # @raise [TypeError] for a non-Array list or non-AsyncResult element
    # @api public
    def self.all_settled(results)
      raise TypeError, "results must be an Array" unless results.is_a?(Array)

      inputs = results.dup
      inputs.each_with_index do |result, index|
        unless result.is_a?(Phronomy::AsyncResult)
          raise TypeError, "results[#{index}] must be a Phronomy::AsyncResult"
        end
      end
      combined = Phronomy::AsyncResult.deferred(name: "all-settled")
      collector = Concurrency::ResultCollector.new(inputs.size)
      combined.complete(collector.close) if inputs.empty?
      inputs.each_with_index do |source, index|
        source.on_complete do
          combined.complete(collector.close) if collector.record([index], source)&.remaining == 0
        end
      end
      combined
    end

    # Creates an unsettled completion handle for framework-owned execution.
    # @api private
    def self.deferred(name: nil, parent: nil)
      new(name: name, parent: parent)
    end

    # Public factories for already-settled values. No execution is started.
    # Always create a base AsyncResult: there is no physical worker to supervise.
    # @param value [Object] already available result
    # @param name [String, nil] optional diagnostic name
    # @return [Phronomy::AsyncResult] a completed base AsyncResult
    # @api public
    def self.completed(value = nil, name: nil)
      Phronomy::AsyncResult.deferred(name: name).tap { |task| task.complete(value) }
    end

    # Represents an already known failure without raising the stored error.
    # Observation through wait_result raises it; on_complete receives it.
    # @param error [Exception] original failure object
    # @param name [String, nil] optional diagnostic name
    # @return [Phronomy::AsyncResult] a failed base AsyncResult
    # @raise [ArgumentError] if error is not an Exception
    # @api public
    def self.failed(error, name: nil)
      raise ArgumentError, "error must be an Exception" unless error.is_a?(Exception)

      Phronomy::AsyncResult.deferred(name: name).tap { |task| task.fail(error) }
    end

    attr_reader :name, :parent

    # @api private
    def initialize(name: nil, parent: nil)
      @name = name
      @parent = parent
      @status = :pending
      @value = nil
      @error = nil
      @mutex = Mutex.new
      @cond = ConditionVariable.new
      @children = []
      @on_complete_callbacks = []
      parent&.register_child(self)
    end

    # @return [Symbol] :pending, :completed, :failed, or :cancelled
    # @api public
    def status
      @mutex.synchronize { @status }
    end

    # @return [Boolean] whether the AsyncResult has reached a terminal state
    # @api public
    def done?
      @mutex.synchronize { TERMINAL_STATES.include?(@status) }
    end

    # @return [Boolean] whether the AsyncResult has not yet reached a terminal state
    # @api public
    def alive?
      !done?
    end

    # Blocks the calling thread until settlement.
    #
    # Callers that cannot block can read settled results or register {#on_complete}.
    # The optional timeout affects only this caller and leaves the result unchanged.
    #
    # @param timeout [Numeric, nil] maximum seconds this caller will block
    # @return [Object] the completed value
    # @raise [Phronomy::TimeoutError] when the waiter-local timeout expires
    # @raise [Exception] the error that settled the AsyncResult
    # @api public
    def wait_result(timeout: nil)
      Phronomy::WaitPolicy.check!(:async_result_wait) { !done? }

      deadline = timeout && monotonic_now + timeout.to_f
      value, error = @mutex.synchronize do
        until TERMINAL_STATES.include?(@status)
          if deadline
            remaining = deadline - monotonic_now
            if remaining <= 0
              raise Phronomy::TimeoutError,
                "timed out waiting for AsyncResult #{@name || "(unnamed)"}"
            end
            @cond.wait(@mutex, remaining)
          else
            @cond.wait(@mutex)
          end
        end
        [@value, @error]
      end

      raise error if error
      value
    end

    # Compatibility wait that does not re-raise the AsyncResult error.
    # Returns self when settled, nil on timeout.
    # @api private
    def join(limit = nil)
      Phronomy::WaitPolicy.check!(:async_result_join) { !done? }

      deadline = limit && monotonic_now + limit.to_f
      @mutex.synchronize do
        until TERMINAL_STATES.include?(@status)
          if deadline
            remaining = deadline - monotonic_now
            return nil if remaining <= 0
            @cond.wait(@mutex, remaining)
          else
            @cond.wait(@mutex)
          end
        end
      end
      self
    end

    # Registers an independent completion notification.
    #
    # The callback may run on the thread settling the result or on the thread
    # registering after settlement. Callbacks must be thread-safe and return quickly.
    # A callback failure is logged and does not suppress delivery to other
    # completion callbacks or change the AsyncResult's already-settled result.
    #
    # @yield [value, error]
    # @return [self]
    # @api public
    def on_complete(&callback)
      raise ArgumentError, "on_complete requires a block" unless callback

      fire_args = nil
      @mutex.synchronize do
        if TERMINAL_STATES.include?(@status)
          fire_args = [@value, @error]
        else
          @on_complete_callbacks << callback
        end
      end
      deliver_completion_callback(callback, *fire_args) if fire_args
      self
    end

    # Settles this AsyncResult successfully. Framework-owned settlement API.
    # @api private
    def complete(value = nil)
      settle!(:completed, value: value)
    end

    # Settles this AsyncResult with a failure. Framework-owned settlement API.
    # @api private
    def fail(error)
      raise ArgumentError, "error is required" unless error
      settle!(:failed, error: error)
    end

    # Settles this AsyncResult as cancelled. Framework-owned settlement API.
    #
    # This method does not propagate backwards into a CancellationToken that may
    # have been used to create the AsyncResult. Tokens can be shared across operations;
    # operation-wide cancellation is owned by the creating API.
    # @api private
    def cancel!(error = Phronomy::CancellationError.new("AsyncResult cancelled"))
      changed = settle!(:cancelled, error: error)
      if changed
        children = @mutex.synchronize { @children.dup }
        children.each { |child| child.cancel!(error) }
      end
      self
    end

    # Creates a derived AsyncResult by transforming this AsyncResult's successful result.
    # @api public
    def map(&block)
      raise ArgumentError, "map requires a block" unless block

      Concurrency::ResultComposition.new(self, flatten: false, &block).start
    end

    # Transform a successful value into the result of another asynchronous step.
    # The block must return an AsyncResult. No implicit wrapping or nested value
    # flattening is performed by map.
    # @return [AsyncResult]
    # @api public
    def flat_map(&block)
      raise ArgumentError, "flat_map requires a block" unless block

      Concurrency::ResultComposition.new(self, flatten: true, &block).start
    end

    # Atomic state observation and removable framework subscriptions.
    # @api private
    def __snapshot
      @mutex.synchronize { [@status, @value, @error] }
    end

    # @api private
    def __unsubscribe(callback)
      @mutex.synchronize { @on_complete_callbacks.delete(callback) }
    end

    # Bound at admission, before application code can attach continuations.
    # @api private
    def __bind_execution(execution)
      @execution_scope = execution
      self
    end

    # @api private
    def __execution_scope
      @execution_scope
    end

    protected

    def register_child(child)
      @mutex.synchronize { @children << child }
    end

    private

    def settle!(new_status, value: nil, error: nil)
      callbacks = nil
      changed = @mutex.synchronize do
        next false if TERMINAL_STATES.include?(@status)

        @status = new_status
        @value = value
        @error = error
        callbacks = @on_complete_callbacks.dup
        @on_complete_callbacks.clear
        @cond.broadcast
        true
      end
      if changed
        callbacks.each do |callback|
          deliver_completion_callback(callback, value, error)
        end
      end
      changed
    end

    def deliver_completion_callback(callback, value, error)
      callback.call(value, error)
    rescue => callback_error
      ExecutionNotifications.report(:on_complete, callback_error)
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
