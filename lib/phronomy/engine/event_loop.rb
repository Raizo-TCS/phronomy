# frozen_string_literal: true

require_relative "../common/managed_object"

module Phronomy
  # Runtime-owned FIFO event loop for registered sessions.
  #
  # EventLoop owns the framework's sole control-plane OS thread. All session
  # lifecycle progression and Phronomy-managed live execution-state mutation
  # happens by short event dispatches on this thread.
  class EventLoop
    include Phronomy::ManagedObject

    SYSTEM_CHANNEL_ID = Event::SYSTEM_CHANNEL_ID

    QUEUE_BACKLOG_WARNING_THRESHOLD = 1_000
    QUEUE_BACKLOG_WARNING_INTERVAL_SECONDS = 60.0

    TERMINAL_MANAGEMENT_EVENTS = %i[finished halted error recovery_required].freeze
    private_constant :TERMINAL_MANAGEMENT_EVENTS

    ActiveSession = Data.define(:target, :reader)
    private_constant :ActiveSession

    ReceiverRegistration = Data.define(:receiver, :cleanup_ready)
    SessionRegistration = Data.define(:receiver, :retirement_handlers)
    private_constant :ReceiverRegistration, :SessionRegistration

    STOP = Object.new.freeze
    WAKE = Object.new.freeze
    private_constant :STOP, :WAKE

    WAIT_ERRORS = {
      async_result_wait: "AsyncResult#wait_result cannot block the EventLoop thread; continue via an event",
      async_result_join: "AsyncResult#join cannot block the EventLoop thread; continue via an event",
      invocation_run: "Synchronous execution cannot block the EventLoop thread",
      invocation_compose: "Synchronous composition cannot block the EventLoop thread"
    }.freeze
    WAIT_ERROR_FOR = ->(operation) { EventLoopReentrancyError.new(WAIT_ERRORS.fetch(operation)) }
    private_constant :WAIT_ERRORS, :WAIT_ERROR_FOR

    def initialize(runtime:)
      @runtime = runtime
      @queue = Phronomy::Concurrency::AsyncQueue.new
      @queue_metrics_mutex = Mutex.new
      @queue_depth = 0
      @max_queue_depth = 0
      @last_queue_backlog_warning_at = nil

      @execution_receivers = {}
      @execution_deliveries = {}
      @session_receivers = {}
      @dispatching_delivery = nil
      @receiver_shutdown_pending = false
      @receiver_shutdown_error = nil
      @unaccepted_retirements = {}
      @active_sessions = {}
      @waiting = {}
      @admitted_session_ids = Set.new

      @lifecycle_mutex = Mutex.new
      @idle_cond = ConditionVariable.new
      @shutdown_mutex = Mutex.new
      @state = :running
      @outstanding_sessions = 0
      @shutdown_status = nil
      @abort_error = nil

      @lag_mutex = Mutex.new
      @last_lag_ns = 0
      @max_lag_ns = 0
      @dispatch_count = 0
      @total_lag_ns = 0

      @thread = Thread.new do
        Phronomy::WaitPolicy.without_blocking(error_for: WAIT_ERROR_FOR) { run_loop }
      end
      @thread.name = "phronomy-event-loop"
    end

    def last_lag_seconds
      @lag_mutex.synchronize { @last_lag_ns } / 1_000_000_000.0
    end

    def max_lag_seconds
      @lag_mutex.synchronize { @max_lag_ns } / 1_000_000_000.0
    end

    def average_lag_seconds
      @lag_mutex.synchronize do
        return 0.0 if @dispatch_count.zero?
        @total_lag_ns.to_f / @dispatch_count / 1_000_000_000.0
      end
    end

    def queue_depth
      @queue_metrics_mutex.synchronize { @queue_depth }
    end

    def max_queue_depth
      @queue_metrics_mutex.synchronize { @max_queue_depth }
    end

    # Internal receiver registration is closed before shutdown tests idleness.
    # Feature constructors are side-effect free and run outside this lock.
    # @api private
    def __register_execution_receiver(key:, receiver:, cleanup_ready: nil)
      unless receiver.is_a?(Phronomy::EventLoopReceiver) && receiver.__bound_to?(self)
        raise ArgumentError, "execution receiver must implement the Engine contract for this EventLoop"
      end
      @lifecycle_mutex.synchronize do
        unless @state == :running
          raise Phronomy::RuntimeShutdownError,
            "EventLoop is #{@state}; execution receivers cannot be registered"
        end
        registration = @execution_receivers[key] ||= ReceiverRegistration.new(receiver: receiver, cleanup_ready: cleanup_ready)
        registration.receiver
      end
    end

    # @api private
    def __execution_receiver(key:)
      @lifecycle_mutex.synchronize { @execution_receivers[key]&.receiver }
    end

    # The same lock covers feature state and Engine's idle decision. Blocks are
    # short state reads/writes, never I/O, delivery callbacks or Runtime calls.
    # @api private
    def __synchronize_execution_state
      @lifecycle_mutex.synchronize do
        yield
      ensure
        @idle_cond.broadcast if runtime_idle_locked?
      end
    end

    # Admission already queued while running may establish its feature slot
    # during drain. A newly requested admission may not do so.
    # @api private
    def __admit_execution(receiver)
      assert_event_loop_thread!
      __synchronize_execution_state do
        accepted_delivery = @dispatching_delivery &&
          @dispatching_delivery[:receiver].equal?(receiver) &&
          @dispatching_delivery[:admission]
        accepting = receiver_registered_locked?(receiver) &&
          (@state == :running || (@state == :draining && accepted_delivery))
        unless accepting
          raise Phronomy::RuntimeShutdownError,
            "EventLoop is #{@state}; new executions are not accepted"
        end
        yield
      end
    end

    # Count accepted deliveries until dispatch finishes, including the interval
    # before a feature admission or session exists. Continuations use registered
    # receivers; new admissions require the running state.
    # @api private
    def __post_execution(receiver, message, admission: false, completion: nil)
      token = Object.new.freeze
      event = Phronomy::Event.new(type: :execution_control,
        target_id: SYSTEM_CHANNEL_ID, payload: token)
      queued_depth = nil
      accepted = @lifecycle_mutex.synchronize do
        next false unless accepting_events? && receiver_registered_locked?(receiver)
        next false if admission && @state != :running

        @execution_deliveries[token] = {
          receiver: receiver, message: message, admission: admission, completion: completion
        }.freeze
        begin
          queued_depth = enqueue([event, monotonic_nanoseconds])
        rescue
          @execution_deliveries.delete(token)
          raise
        end
        true
      end
      return false unless accepted

      check_queue_backlog(queued_depth, event)
      true
    end

    # @api private
    def __receiver_cleanup_complete?
      @lifecycle_mutex.synchronize do
        @receiver_shutdown_error.nil? && @unaccepted_retirements.empty?
      end
    end

    # Management can claim a normal exit only after the dispatcher has
    # stopped. A join timeout may defer that claim until reconciliation.
    # @api private
    def __finish_joined_receivers
      error = @lifecycle_mutex.synchronize do
        return if thread_alive? || !@receiver_shutdown_pending
        @receiver_shutdown_pending = false
        @abort_error
      end
      shutdown_receivers(error)
    end

    # A joined original dispatcher cannot deliver more commands. Pool shutdown
    # and domain-specific attempt completion are independent requirements.
    # @api private
    def __stopped_workers_quiescent?
      !thread_alive? && @lifecycle_mutex.synchronize { @receivers_stopped == true } &&
        @runtime.__stopped_workers_quiescent?
    end

    # Dispose only the stopped session retained for this exact receiver and
    # operation. Its owner accepts the independent durable disposition before
    # the dispatcher drops its matching record. The block performs no I/O.
    # @api private
    def __transfer_stopped_session(receiver, session_id, operation)
      @lifecycle_mutex.synchronize do
        entry = @stopped_session_owners&.fetch(session_id, nil)
        if entry && (!entry.first.equal?(receiver) || !entry.last.equal?(operation))
          raise Phronomy::Error, "stopped session belongs to another terminal operation"
        end
        yield !entry.nil?
        @stopped_session_owners.delete(session_id) if entry
      end
    end

    # Receivers affirm their stopped custody under this same lifecycle lock.
    # @api private
    def __stopped_cleanup_verified?
      @lifecycle_mutex.synchronize do
        !thread_alive? && @receivers_stopped && @receiver_shutdown_error.nil? && !@abandoned_transport &&
          !@stopped_session_owners&.any? && runtime_idle_locked? &&
          @execution_receivers.each_value.all? { |registration| registration.cleanup_ready&.call }
      end
    end

    def register(session, completion: nil, receiver: nil, retirement_handlers: {}, reader: nil,
      admission: false, on_rejected: nil)
      if current? && !completion.is_a?(Phronomy::AsyncResult)
        raise Phronomy::Error,
          "Cannot call a synchronous invocation API from an EventLoop action. " \
          "Schedule work asynchronously instead."
      end

      completion_handle = completion || Phronomy::Concurrency::AsyncQueue.new
      event = Phronomy::Event.new(
        type: :start,
        target_id: SYSTEM_CHANNEL_ID,
        payload: {session: session, completion: completion_handle, reader: reader}
      )
      queued_depth = nil

      @lifecycle_mutex.synchronize do
        ensure_accepting_registrations!
        if admission && @state != :running
          raise RuntimeShutdownError, "EventLoop is #{@state}; new sessions are not accepted"
        end
        if @admitted_session_ids.include?(session.id) ||
            @session_receivers.key?(session.id) || @unaccepted_retirements.key?(session.id)
          raise Phronomy::Error,
            "Session #{session.id.inspect} is already registered"
        end

        if receiver
          unless receiver_registered_locked?(receiver)
            raise ArgumentError, "execution receiver is not registered on this EventLoop"
          end
          @session_receivers[session.id] = SessionRegistration.new(
            receiver: receiver, retirement_handlers: retirement_handlers.dup.freeze
          )
        elsif !retirement_handlers.empty?
          raise ArgumentError, "retirement handlers require a registered execution receiver"
        end
        @admitted_session_ids.add(session.id)
        @outstanding_sessions += 1
        begin
          queued_depth = enqueue([event, monotonic_nanoseconds])
        rescue
          @session_receivers.delete(session.id)
          @admitted_session_ids.delete(session.id)
          @outstanding_sessions -= 1
          @idle_cond.broadcast if runtime_idle_locked?
          raise
        end
      end

      check_queue_backlog(queued_depth, event)
      completion_handle
    rescue
      # Only this registration boundary can attest that admission never
      # happened. Notify outside the lifecycle lock, after any rollback.
      on_rejected&.call if queued_depth.nil?
      raise
    end

    def post(event)
      queued_depth = nil
      accepted = @lifecycle_mutex.synchronize do
        next false unless accepting_events?

        terminal_session_id = nil
        if terminal_management_event?(event)
          terminal_session_id = event.payload.fetch(Event::SESSION_ID_KEY)
          @admitted_session_ids.delete(terminal_session_id)
        end

        begin
          queued_depth = enqueue([event, monotonic_nanoseconds])
        rescue
          @admitted_session_ids.add(terminal_session_id) if terminal_session_id
          raise
        end
        true
      end
      return false unless accepted

      check_queue_backlog(queued_depth, event)
      true
    end

    # An active session may continue until other deliveries or due timers
    # need the dispatcher. No application code runs under either queue lock.
    # @api private
    def __dispatch_turn
      return :stop unless @lifecycle_mutex.synchronize { accepting_events? }
      return :yield unless @queue.empty?
      return :yield if @runtime.__timer_queue.seconds_until_next == 0

      :continue
    end

    def post_to_session(event)
      if event.target_id == SYSTEM_CHANNEL_ID
        raise ArgumentError, "post_to_session cannot target the system channel"
      end

      queued_depth = nil
      accepted = @lifecycle_mutex.synchronize do
        next false unless accepting_events?
        next false unless @admitted_session_ids.include?(event.target_id)

        queued_depth = enqueue([event, monotonic_nanoseconds])
        true
      end
      return false unless accepted

      check_queue_backlog(queued_depth, event)
      true
    end

    # Resolve feature identity and enqueue to a live session under one lock. The
    # receiver supplies only a short lookup; dispatch still uses the FIFO.
    # @api private
    def __route_execution_event(receiver)
      event = nil
      queued_depth = nil
      accepted = @lifecycle_mutex.synchronize do
        next false unless accepting_events? && receiver_registered_locked?(receiver)
        event = yield
        next false unless event && @admitted_session_ids.include?(event.target_id)

        queued_depth = enqueue([event, monotonic_nanoseconds])
        true
      end
      return false unless accepted

      check_queue_backlog(queued_depth, event)
      true
    end

    # Only the reader installed at registration can inspect a started target.
    # Admission may already be closed while its terminal message is queued.
    # @api private
    def __read_session(id, reader:)
      assert_event_loop_thread!
      entry = @active_sessions[id.to_s]
      return unless entry&.reader&.equal?(reader)

      entry.reader.call(entry.target)
    end

    def wake
      @queue.push(WAKE)
      true
    rescue ClosedQueueError
      false
    end

    def admitted_session?(session_id)
      @lifecycle_mutex.synchronize { @admitted_session_ids.include?(session_id) }
    end

    def current?
      Thread.current.equal?(@thread)
    end

    def state
      @lifecycle_mutex.synchronize { @state }
    end

    def begin_draining
      @lifecycle_mutex.synchronize do
        @state = :draining if @state == :running
      end
      self
    end

    def idle?
      @lifecycle_mutex.synchronize { runtime_idle_locked? }
    end

    def wait_until_idle(deadline)
      @lifecycle_mutex.synchronize do
        until runtime_idle_locked?
          remaining = deadline - monotonic_now
          return false if remaining <= 0
          @idle_cond.wait(@lifecycle_mutex, remaining)
        end
        true
      end
    end

    def stop_and_join(deadline:)
      @shutdown_mutex.synchronize do
        return @shutdown_status if @shutdown_status

        if state == :failed
          join_until(deadline)
          @shutdown_status = :failed
          return @shutdown_status
        end

        # Timer callbacks can enqueue final session events during pool drain.
        # Give those accepted sessions the rest of the same shutdown budget.
        wait_until_idle(deadline) if state == :draining
        begin_stopping_if_idle
        join_until(deadline)

        @shutdown_status = if thread_alive?
          @lifecycle_mutex.synchronize do
            @state = :failed
            @abort_error = Phronomy::RuntimeShutdownError.new(
              "EventLoop drain deadline expired; retained work requires recovery"
            )
            # An executing callback finishes cooperatively. A dispatcher
            # that has already handed off cleanup no longer reads the queue.
            @queue.push(STOP) unless @receiver_shutdown_pending
          end
          :cancel_timeout
        elsif state == :failed
          :failed
        else
          finalize_terminated(:terminated)
        end
      end
    end

    def shutdown(deadline:, cancel_grace: deadline)
      stop_and_join(deadline: deadline)
    end

    def thread_alive?
      @thread&.alive? || false
    end

    alias_method :task_alive?, :thread_alive?

    private

    def dispatch_execution(token)
      delivery = @lifecycle_mutex.synchronize { @execution_deliveries[token] }
      return unless delivery

      @dispatching_delivery = delivery
      delivery[:receiver].deliver(delivery[:message])
    rescue => error
      complete_waiter(delivery[:completion], error) if delivery
      raise
    ensure
      @dispatching_delivery = nil
      @lifecycle_mutex.synchronize do
        @execution_deliveries.delete(token)
        @idle_cond.broadcast if runtime_idle_locked?
      end
    end

    def run_loop
      loop do
        break if @abort_error

        fire_due_timers
        timeout = @runtime.__timer_queue.seconds_until_next
        item = dequeue(timeout: timeout)
        next if item.nil? || item.equal?(WAKE)
        break if item.equal?(STOP)

        event, posted_at_ns = item
        dequeued_at_ns = monotonic_nanoseconds
        lag_ns = dequeued_at_ns - posted_at_ns
        update_lag_metrics(lag_ns)
        check_starvation_lag(lag_ns, event)

        dispatch_start_ns = dequeued_at_ns
        dispatch(event)
        check_dispatch_time(dispatch_start_ns, event)
      end
      fire_due_timers unless @abort_error
      # A deadline can expire during the last callback. Decide who owns
      # receiver shutdown under the same lock that records the timeout.
      error = @lifecycle_mutex.synchronize do
        @receiver_shutdown_pending = @abort_error.nil?
        @abort_error
      end
      cleanup_abandoned_work(error) if error
    rescue => error
      notify_unexpected_dispatcher_failure(error)
      raise
    ensure
      @lifecycle_mutex.synchronize { @idle_cond.broadcast }
    end

    def fire_due_timers
      @runtime.__timer_queue.fire_due
    end

    def dispatch(event)
      if event.target_id == SYSTEM_CHANNEL_ID
        dispatch_management(event)
        return
      end

      entry = @active_sessions[event.target_id]
      if entry
        entry.target.handle(event)
      else
        warn(
          "[Phronomy::EventLoop] Dropped event #{event.type.inspect} — " \
          "no handler for target_id #{event.target_id.inspect}"
        )
      end
    end

    def dispatch_management(event)
      case event.type
      when :finished, :halted, :error
        session_id = event.payload.fetch(Event::SESSION_ID_KEY)
        # A late terminal message cannot bypass a refused custody transfer.
        return if @unaccepted_retirements.key?(session_id)

        session = @active_sessions.delete(session_id)
        waiter = @waiting.delete(session_id)
        decrement_outstanding if session
        @lifecycle_mutex.synchronize { @session_receivers.delete(session_id) }
        complete_waiter(waiter, event.payload.fetch(:result))
      when :start
        session = event.payload.fetch(:session)
        waiter = event.payload[:completion]
        @active_sessions[session.id] = ActiveSession.new(session, event.payload[:reader])
        @waiting[session.id] = waiter if waiter
        session.start
      when :execution_control
        dispatch_execution(event.payload)
      when :recovery_required
        retire_execution(event.payload)
      end
    end

    def retire_execution(payload)
      session_id = payload.fetch(Event::SESSION_ID_KEY)
      pending = @unaccepted_retirements[session_id]
      session = @active_sessions.delete(session_id)
      return unless session || pending

      registration = pending ? pending.fetch(:registration) :
        @lifecycle_mutex.synchronize { @session_receivers[session_id] }
      unless registration
        decrement_outstanding if session
        return
      end

      retirement = pending ? pending.fetch(:retirement) :
        ExecutionRetirement.new(reason: :recovery_required, error: payload[:error])
      # Retain the source and recipient before calling the recipient. Neither a
      # throw nor an untyped return may silently discharge completion custody.
      # Moving the session count to retained custody is one idle-accounting step.
      @lifecycle_mutex.synchronize do
        @outstanding_sessions -= 1 if session && @outstanding_sessions.positive?
        @session_receivers.delete(session_id)
        @unaccepted_retirements[session_id] = {
          retirement: retirement, registration: registration, error: nil
        }.freeze
      end
      handlers = registration.retirement_handlers
      adopter = handlers[:adopt]
      acceptance = begin
        if adopter
          adopter.call(session_id, retirement)
        else
          handlers[:retired]&.call(session_id, reason: retirement.reason)
        end
      rescue => error
        record_retirement_error(session_id, error)
        return
      end
      if !adopter
        release_retirement_custody(session_id)
      elsif retirement.accepted_by?(acceptance)
        finish_retirement(session_id, retirement)
      else
        record_retirement_error(session_id, Phronomy::Error.new(
          "Execution receiver did not accept retirement custody for #{session_id.inspect}"
        ))
      end
    end

    def record_retirement_error(session_id, error)
      @lifecycle_mutex.synchronize do
        pending = @unaccepted_retirements.fetch(session_id)
        @unaccepted_retirements[session_id] = pending.merge(error: error).freeze
      end
    end

    def finish_retirement(session_id, retirement)
      waiter = @waiting.delete(session_id)
      release_retirement_custody(session_id)
      complete_waiter(waiter, retirement)
    end

    def release_retirement_custody(session_id)
      @lifecycle_mutex.synchronize do
        @unaccepted_retirements.delete(session_id)
        @idle_cond.broadcast if runtime_idle_locked?
      end
    end

    def terminal_management_event?(event)
      event.target_id == SYSTEM_CHANNEL_ID &&
        TERMINAL_MANAGEMENT_EVENTS.include?(event.type) &&
        event.payload.is_a?(Hash) &&
        event.payload.key?(Event::SESSION_ID_KEY)
    end

    def begin_stopping_if_idle
      @lifecycle_mutex.synchronize do
        return false unless @state == :draining
        return false unless runtime_idle_locked?

        @state = :stopping
        @queue.push(STOP)
        true
      end
    end

    def confirm_retained_retirements
      @unaccepted_retirements.dup.each do |id, pending|
        retirement = pending.fetch(:retirement)
        waiter = @waiting[id]
        next unless waiter.is_a?(Phronomy::AsyncResult) && !waiter.done?
        acknowledge = pending.fetch(:registration).retirement_handlers[:acknowledge]
        acceptance = begin
          acknowledge&.call(id, retirement)
        rescue => error
          record_retirement_error(id, error)
          next
        end
        finish_retirement(id, retirement) if retirement.accepted_by?(acceptance)
      end
    end

    def cleanup_abandoned_work(error)
      confirm_retained_retirements
      queued = drain_queued_items
      @lifecycle_mutex.synchronize do
        @stopped_session_owners = {}
        @active_sessions.each_key do |id|
          next unless @waiting.key?(id)
          registration = @session_receivers[id]
          operation = registration&.retirement_handlers&.fetch(:stopped_owner, nil)&.call(id)
          @stopped_session_owners[id] = [registration.receiver, operation].freeze if operation
        end
        @abandoned_transport ||= @outstanding_sessions != @stopped_session_owners.size || !@execution_deliveries.empty? ||
          !@unaccepted_retirements.empty? || queued.any? { |item| !item.equal?(STOP) && !item.equal?(WAKE) }
      end
      queued.each do |item|
        next if item.equal?(STOP) || item.equal?(WAKE)

        event, = item
        next unless event.target_id == SYSTEM_CHANNEL_ID
        next unless event.type == :start
        complete_waiter(event.payload[:completion], error)
      end

      @waiting.delete_if do |session_id, waiter|
        next false if @unaccepted_retirements.key?(session_id)

        complete_waiter(waiter, error)
        true
      end
      @active_sessions.clear
      deliveries = @lifecycle_mutex.synchronize do
        pending = @execution_deliveries.values
        @execution_deliveries.clear
        @session_receivers.clear
        @admitted_session_ids.clear
        @outstanding_sessions = 0
        @idle_cond.broadcast
        pending
      end
      deliveries.each { |delivery| complete_waiter(delivery[:completion], error) }
      shutdown_receivers(error)
    end

    def drain_queued_items
      items = []
      loop do
        item = dequeue(timeout: 0)
        break unless item
        items << item
      end
      items
    end

    def notify_unexpected_dispatcher_failure(error)
      @lifecycle_mutex.synchronize do
        @state = :failed
        @admitted_session_ids.clear
        @idle_cond.broadcast
      end
      cleanup_abandoned_work(error)
      @runtime.__event_loop_failed(error)
    end

    def accepting_events?
      %i[running draining].include?(@state)
    end

    def ensure_accepting_registrations!
      return if accepting_events?
      raise Phronomy::RuntimeShutdownError,
        "EventLoop is #{@state}; new sessions are not accepted"
    end

    def assert_event_loop_thread!
      return if current?

      raise Phronomy::Error,
        "Phronomy-managed live execution state may only be mutated on EventLoop"
    end

    def decrement_outstanding
      @lifecycle_mutex.synchronize do
        @outstanding_sessions -= 1 if @outstanding_sessions.positive?
        @idle_cond.broadcast if runtime_idle_locked?
      end
    end

    def runtime_idle_locked?
      @outstanding_sessions.zero? && @execution_deliveries.empty? &&
        @unaccepted_retirements.empty? &&
        @execution_receivers.each_value.all? { |registration| registration.receiver.idle? }
    end

    def receiver_registered_locked?(receiver)
      @execution_receivers.each_value.any? { |registration| registration.receiver.equal?(receiver) }
    end

    def join_until(deadline)
      remaining = deadline - monotonic_now
      return if remaining <= 0
      @thread&.join(remaining)
    rescue
      nil
    end

    def finalize_terminated(status)
      @lifecycle_mutex.synchronize do
        @state = :terminated
        @admitted_session_ids.clear
        @session_receivers.clear
        @thread = nil
        @idle_cond.broadcast
      end
      __finish_joined_receivers
      @receiver_shutdown_error ? :failed : status
    end

    def shutdown_receivers(error)
      @execution_receivers.each_value do |registration|
        registration.receiver.shutdown(error: error)
      rescue => caught
        @receiver_shutdown_error ||= caught
      end
      @lifecycle_mutex.synchronize { @receivers_stopped = @receiver_shutdown_error.nil? }
      @runtime.__event_loop_failed(@receiver_shutdown_error) if @receiver_shutdown_error
    end

    def complete_waiter(waiter, payload)
      return unless waiter

      if waiter.is_a?(Phronomy::AsyncResult)
        payload.is_a?(Exception) ? waiter.fail(payload) : waiter.complete(payload)
      else
        waiter.push(payload)
      end
    end

    def enqueue(item)
      depth = @queue_metrics_mutex.synchronize do
        @queue_depth += 1
        @max_queue_depth = @queue_depth if @queue_depth > @max_queue_depth
        @queue_depth
      end
      @queue.push(item)
      depth
    rescue
      @queue_metrics_mutex.synchronize do
        @queue_depth -= 1 if @queue_depth.positive?
      end
      raise
    end

    def dequeue(timeout: nil)
      item = nil
      begin
        item = @queue.pop(timeout: timeout)
      ensure
        if item && !item.equal?(WAKE) && !item.equal?(STOP)
          @queue_metrics_mutex.synchronize do
            @queue_depth -= 1 if @queue_depth.positive?
          end
        end
      end
      item
    end

    def check_queue_backlog(depth, event)
      return unless depth >= QUEUE_BACKLOG_WARNING_THRESHOLD

      now = monotonic_now
      max_depth = nil
      should_warn = @queue_metrics_mutex.synchronize do
        last = @last_queue_backlog_warning_at
        if last && (now - last) < QUEUE_BACKLOG_WARNING_INTERVAL_SECONDS
          next false
        end
        @last_queue_backlog_warning_at = now
        max_depth = @max_queue_depth
        true
      end
      return unless should_warn

      warn_queue_backlog(
        "[Phronomy::EventLoop] Queue backlog is high: " \
          "depth=#{depth} max_depth=#{max_depth} " \
          "threshold=#{QUEUE_BACKLOG_WARNING_THRESHOLD} " \
          "event=#{event.type.inspect} target_id=#{event.target_id.inspect}."
      )
    end

    def warn_queue_backlog(message)
      logger = Phronomy::RuntimeSettings.current.logger
      logger ? logger.warn(message) : Kernel.warn(message)
    rescue
      nil
    end

    def update_lag_metrics(lag_ns)
      @lag_mutex.synchronize do
        @last_lag_ns = lag_ns
        @max_lag_ns = lag_ns if lag_ns > @max_lag_ns
        @total_lag_ns += lag_ns
        @dispatch_count += 1
      end
    end

    def check_starvation_lag(lag_ns, event)
      threshold = Phronomy::RuntimeSettings.current.event_loop_starvation_threshold_seconds
      return unless threshold
      return unless lag_ns > (threshold * 1_000_000_000)

      Phronomy::RuntimeSettings.current.logger&.warn do
        "[Phronomy::EventLoop] Starvation detected: event #{event.type.inspect} " \
          "for target #{event.target_id.inspect} waited " \
          "#{format("%.3f", lag_ns / 1_000_000_000.0)}s in queue " \
          "(threshold: #{threshold}s)"
      end
    end

    def check_dispatch_time(dispatch_start_ns, event)
      threshold = Phronomy::RuntimeSettings.current.event_loop_dispatch_threshold_seconds
      return unless threshold

      elapsed_ns = monotonic_nanoseconds - dispatch_start_ns
      return unless elapsed_ns > (threshold * 1_000_000_000)

      Phronomy::RuntimeSettings.current.logger&.warn do
        "[Phronomy::EventLoop] Long dispatch: event #{event.type.inspect} " \
          "for target #{event.target_id.inspect} took " \
          "#{format("%.3f", elapsed_ns / 1_000_000_000.0)}s on the EventLoop thread " \
          "(threshold: #{threshold}s). Move blocking I/O to OffloadPool."
      end
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def monotonic_nanoseconds
      Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
    end
  end
end
