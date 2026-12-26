# frozen_string_literal: true

module Phronomy
  # Defines how a batch or a single composition advances and ends. Each
  # request gets its own parent and a session supplied by composition.
  # @api private
  class InvocationRunner
    class << self
      attr_writer :provider

      def current
        @provider&.call || raise(ConfigurationError, "Invocation runner has not been configured")
      end
    end

    attr_reader :backend

    def initialize(backend:, after:, &open_session)
      @after = after
      @backend = backend
      @open_session = open_session
    end

    def start(scope:, max_concurrency:, deadline:, cancellation_token:, &starter)
      Parent.new(scope, max_concurrency, deadline, cancellation_token, starter, @after).start(&@open_session)
    end

    # The transition methods run only on event delivery. No callback
    # tests the clock or advances the session directly.
    class Phase
      attr_accessor :context, :current_event
      attr_reader :phase

      def child_completed
        return false unless @phase == "running"
        @phase = "completed" if context.receive(current_event.payload)
        true
      end

      def resume
        return false unless @phase == "running"
        context.resume(current_event.payload)
        true
      end

      def cancel
        return false unless @phase == "running"
        context.decide(current_event.payload)
        @phase = "cancelled"
        true
      end
    end
    private_constant :Phase

    class Parent
      MACHINE = {
        entry_point: :running,
        entry_actions: {running: ->(parent) { parent.begin_work }}.freeze,
        declared_states: %i[running completed cancelled].freeze,
        auto_state_set: {}.freeze, wait_state_names: [].freeze,
        recursion_limit: 32, recursion_limit_scope: :automatic_chain,
        external_events: %i[child_completed resume cancel].to_h { |name| [name, [{from: :running}]] }.freeze,
        phase_machine_class: Phase
      }.freeze
      Watch = Data.define(:source, :positions)

      def initialize(scope, limit, deadline, token, starter, after)
        @after = after
        @scope = scope
        @limit = limit || @scope.count
        @deadline = deadline
        @token = token
        @starter = starter
        @next_index = @active = 0
        @watching = {}.compare_by_identity
        @subscriptions = Concurrency::ResultSubscriptions.new
        @result = AsyncResult.deferred(name: "execution")
        @decision_mutex = Mutex.new
      end

      def start
        if (reason = initial_decision)
          decide(reason)
          return publish
        end

        @session = yield(context: self, **MACHINE)
        delivery = AsyncResult.deferred(name: "execution-session")
        delivery.on_complete { |_, error| publish(error) }
        register(delivery)
        @result
      rescue => error
        reject(error)
      end

      def begin_work
        return if @decision

        @subscriptions.explicit_cancellation(@token) { @session.post(:cancel, :cancelled) }
        if @deadline
          remaining = @deadline.remaining_seconds
          if remaining.zero?
            @session.post(:cancel, :timeout)
            return
          end
          unsubscribe = @after.call(remaining) { @session.post(:cancel, :timeout) }
          @subscriptions.add(&unsubscribe)
        end
        advance(first: true) unless @token.cancelled?
        nil
      end

      def resume(ticket)
        return unless @resume && ticket.equal?(@resume)
        @resume = nil
        advance(first: true)
      end

      def receive(watch)
        return false unless @watching[watch.source].equal?(watch)
        @watching.delete(watch.source)
        progress = @scope.record(watch.positions, watch.source)
        return false unless progress

        @active -= progress.positions.size
        if progress.remaining.zero?
          decide(:completed)
          true
        else
          advance(first: false) unless @resume
          false
        end
      end

      # Freeze the cutoff before notifying owned operations. A terminal event
      # may never be delivered, so keep the decision until publication.
      def decide(reason, cause = nil)
        @decision_mutex.synchronize do
          return if @decision
          @decision = [reason, @scope.close, cause]
          @starter = nil
        end
        @subscriptions.close
        unless reason == :completed
          message = (reason == :timeout) ? "Execution deadline exceeded" : "Execution #{reason}"
          @scope.cancel(CancellationError.new(message))
        end
      end

      private

      def initial_decision
        return :cancelled if @token.cancelled?
        return :timeout if @deadline&.expired?
        :completed if @scope.count.zero?
      end

      def register(delivery)
        refused = false
        @session.register(completion: delivery, admission: true, on_rejected: -> { refused = true })
      rescue => error
        return reject(error) if refused

        # A lost reply can leave a live session. Close the scope first, then
        # let the dispatcher retire any accepted copy, without resubmission.
        publish(error)
        @session.post(:cancel, :incomplete) if @session.admitted?
      end

      def reject(error)
        decide(:rejected)
        @result.fail(error)
        @result
      end

      def advance(first:)
        while @next_index < @scope.count && @active < @limit
          unless first
            case @session.dispatch_turn
            when :stop then return
            when :yield then return reserve_resume
            end
          end
          first = false
          starter = @decision_mutex.synchronize { @starter }
          return unless starter
          index = @next_index
          @next_index += 1
          @active += 1
          watch(index, start_one(starter, index))
        end
      end

      def reserve_resume
        @resume = Object.new.freeze
        @session.post(:resume, @resume, failure_message: "Could not resume execution")
      end

      def start_one(starter, index)
        result = starter.call(index)
        unless result.is_a?(AsyncResult)
          raise TypeError, "Starter at position #{index} must return a Phronomy::AsyncResult"
        end
        result
      rescue => error
        AsyncResult.failed(error, name: "execution-job-#{index}")
      end

      def watch(index, source)
        if (watch = @watching[source])
          watch.positions << index
        else
          watch = @watching[source] = Watch.new(source, [index])
          @subscriptions.result(source) { @session.post(:child_completed, watch) }
        end
      end

      def publish(error = nil)
        decide(:incomplete, error)
        reason, outcomes, cause = @decision
        case reason
        when :completed then @result.complete(outcomes)
        when :cancelled then @result.cancel!(ExecutionCancellationError.new(outcomes: outcomes))
        when :timeout then @result.fail(ExecutionTimeoutError.new(outcomes: outcomes))
        when :incomplete then @result.fail(incomplete_error(outcomes, cause))
        end
        @result
      end

      def incomplete_error(outcomes, cause)
        raise ExecutionIncompleteError.new(outcomes: outcomes), cause: cause
      rescue ExecutionIncompleteError => error
        error
      end
    end
    private_constant :Parent
  end
end
