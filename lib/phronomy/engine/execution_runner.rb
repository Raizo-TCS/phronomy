# frozen_string_literal: true

module Phronomy
  # Each request owns one parent session. Only its dispatcher advances the
  # cursor, returns capacity or decides the outcome of an accepted request.
  # @api private
  class ExecutionRunner
    def initialize(runtime:)
      @runtime = runtime
    end

    def start(scope:, max_concurrency:, deadline:, cancellation_token:, &starter)
      Parent.new(scope, max_concurrency, deadline, cancellation_token, starter).start(@runtime)
    end

    # The transition methods run only on delivery by FSMSession. No callback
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
      EVENTS = %i[child_completed resume cancel].to_h { |name| [name, [{from: :running}]] }.freeze
      ENTRY = {running: ->(parent) { parent.begin_work }}.freeze
      Watch = Data.define(:source, :positions)

      def initialize(scope, limit, deadline, token, starter)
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

      def start(runtime)
        if (reason = initial_decision)
          decide(reason)
          return publish
        end

        @loop = runtime.event_loop
        @timers = runtime.__timer_queue
        session = build_session
        @sink = session.event_sink
        delivery = AsyncResult.deferred(name: "execution-session")
        delivery.on_complete { |_, error| publish(error) }
        register(session, delivery)
        @result
      rescue => error
        reject(error)
      end

      def begin_work
        return if @decision

        @subscriptions.explicit_cancellation(@token) { @sink.post(:cancel, :cancelled) }
        if @deadline
          remaining = @deadline.remaining_seconds
          if remaining.zero?
            @sink.post(:cancel, :timeout)
            return
          end
          callback = -> { @sink.post(:cancel, :timeout) }
          @timers.schedule(seconds: remaining, &callback)
          @subscriptions.add { @timers.cancel(callback) }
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

      def build_session
        FSMSession.new(context: self, entry_point: :running, entry_actions: ENTRY,
          auto_state_set: {}, declared_states: %i[running completed cancelled],
          wait_state_names: [], external_events: EVENTS, phase_machine_class: Phase,
          recursion_limit: 32, recursion_limit_scope: :automatic_chain, event_loop: @loop)
      end

      def register(session, delivery)
        refused = false
        @loop.register(session, completion: delivery, admission: true, on_rejected: -> { refused = true })
      rescue => error
        return reject(error) if refused

        # A lost reply can leave a live session. Close the scope first, then
        # let the dispatcher retire any accepted copy, without resubmission.
        publish(error)
        @sink.post(:cancel, :incomplete) if @loop.admitted_fsm_session?(session.id)
      end

      def reject(error)
        decide(:rejected)
        @result.fail(error)
        @result
      end

      def advance(first:)
        while @next_index < @scope.count && @active < @limit
          unless first
            case @loop.__dispatch_turn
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
        return if @sink.post(:resume, @resume)
        raise RuntimeShutdownError, "Could not resume execution"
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
          @subscriptions.result(source) { @sink.post(:child_completed, watch) }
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
