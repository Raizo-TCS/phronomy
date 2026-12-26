# frozen_string_literal: true

require_relative "../common/managed_object"

require_relative "runtime/timer_queue"
require_relative "runtime/shutdown_result"
require_relative "runtime/timer_service"

module Phronomy
  class Runtime
    include Phronomy::ManagedObject

    @instance_mutex = Mutex.new

    class << self
      def instance
        instance_mutex.synchronize { @instance ||= new }
      end

      # Lookup only: diagnostics must not initialize the default Runtime.
      # @api private
      def __default_if_initialized
        instance_mutex.synchronize { @instance }
      end

      def default_if_initialized_for_test
        __default_if_initialized
      end

      def replace_default_for_test(runtime)
        instance_mutex.synchronize do
          previous = @instance
          @instance = runtime
          previous
        end
      end

      def restore_default_for_test(runtime)
        instance_mutex.synchronize { @instance = runtime }
      end

      def reset_default!(timeout: Phronomy::RuntimeSettings.current.event_loop_stop_grace_seconds)
        runtime = instance_mutex.synchronize { @instance }
        return ShutdownResult.not_started unless runtime

        result = runtime.shutdown(timeout: timeout)
        unless result.cleanup_complete? || runtime.__deferred_cleanup_finalized?
          raise Phronomy::RuntimeShutdownError,
            "Runtime cleanup is incomplete; default Runtime was retained"
        end

        instance_mutex.synchronize do
          @instance = nil if @instance.equal?(runtime)
        end
        result
      end

      def in_event_loop_context?
        Phronomy::WaitPolicy.blocking_forbidden?
      end

      private

      def instance_mutex
        @instance_mutex ||= Mutex.new
      end
    end

    def initialize
      @timer_service = TimerService.new
      @pool_registry = Phronomy::Concurrency::PoolRegistry.new(
        timer_queue_provider: -> { timer_queue }
      )
      @shutdown_participants = {}
      @shutdown_participant_error = nil
      @lifecycle_mutex = Mutex.new
      @shutdown_mutex = Mutex.new
      @state = :running
      @event_loop = nil
      @failure = nil
      @shutdown_result = nil
    end

    def state
      @lifecycle_mutex.synchronize { @state }
    end

    def offload(
      pool_size: Phronomy::RuntimeSettings.current.offload_pool_size,
      queue_size: Phronomy::RuntimeSettings.current.offload_queue_size
    )
      ensure_accepting_work!
      @pool_registry.default_pool(pool_size: pool_size, queue_size: queue_size)
    end

    def pool(name, size: 10, queue_size: 100)
      ensure_accepting_work!
      @pool_registry.named_pool(name, size: size, queue_size: queue_size)
    end

    # Lookup only; retained pools remain observable during and after shutdown.
    # @api private
    def __stopped_workers_quiescent?
      @lifecycle_mutex.synchronize { !@shutdown_result.nil? } && @pool_registry.terminated?
    end

    # @api private
    def __offload_if_initialized
      @pool_registry.default_pool_if_initialized
    end

    def timer_queue
      ensure_accepting_work!
      timer = @timer_service.timer_queue
      event_loop
      timer
    end

    def __timer_queue
      @timer_service.timer_queue
    end

    # Lookup only; inspection must not create an EventLoop during shutdown.
    # @api private
    def __event_loop_if_initialized
      @lifecycle_mutex.synchronize { @event_loop }
    end

    # Shares one internal participant per key for this Runtime's lifetime.
    # begin_draining must be idempotent, nonblocking and must not call Runtime:
    # admission closes under the same lifecycle lock as registration.
    # wait_until_idle receives an absolute monotonic deadline and returns a Boolean.
    # Optional after_runtime_shutdown runs outside the lifecycle lock only after
    # all waits succeed, EventLoop stops, and pools/timer finish shutdown. It must
    # be idempotent, short, and perform no I/O. Exceptions mark cleanup incomplete.
    # This is a shutdown contract, not an application extension point.
    # @api private
    def __register_shutdown_participant(key:, participant:)
      unless participant.respond_to?(:begin_draining) && participant.respond_to?(:wait_until_idle)
        raise ArgumentError, "shutdown participant must implement begin_draining and wait_until_idle"
      end

      @lifecycle_mutex.synchronize do
        unless @state == :running
          raise Phronomy::RuntimeShutdownError,
            "Runtime is #{@state}; shutdown participants cannot be registered"
        end
        @shutdown_participants[key] ||= participant
      end
    end

    # Lookup only: never registers a participant or reopens its admission gate.
    # Retained participants remain available during and after shutdown.
    # @api private
    def __shutdown_participant(key:)
      @lifecycle_mutex.synchronize { @shutdown_participants[key] }
    end

    def event_loop
      @lifecycle_mutex.synchronize do
        case @state
        when :running
          unless @event_loop
            @event_loop = EventLoop.new(runtime: self)
            @timer_service.wake_with { @event_loop&.wake }
          end
          @event_loop
        when :draining
          return @event_loop if @event_loop

          raise Phronomy::RuntimeShutdownError,
            "EventLoop was not initialized before Runtime shutdown began"
        else
          raise Phronomy::RuntimeShutdownError,
            "Runtime is #{@state}; EventLoop is unavailable"
        end
      end
    end

    def event_loop_current?
      loop_instance = @lifecycle_mutex.synchronize { @event_loop }
      loop_instance&.current? || false
    end

    def __event_loop_failed(error)
      @lifecycle_mutex.synchronize do
        return if @shutdown_result || @state == :terminated

        @failure ||= error
        @state = :failed
        begin_draining_participants
      end
    end

    def shutdown(
      timeout: Phronomy::RuntimeSettings.current.event_loop_stop_grace_seconds,
      cancel_grace: timeout
    )
      if event_loop_current?
        raise Phronomy::RuntimeShutdownReentrancyError,
          "Runtime#shutdown must be called from an external management thread"
      end
      validate_timeout!(timeout, :timeout)
      validate_timeout!(cancel_grace, :cancel_grace)

      @shutdown_mutex.synchronize do
        return @shutdown_result if @shutdown_result

        drain_deadline = monotonic_now + timeout
        loop_instance, participants = @lifecycle_mutex.synchronize do
          @event_loop&.begin_draining
          @state = :draining unless @state == :failed
          begin_draining_participants
          [@event_loop, @shutdown_participants.values]
        end

        participants_idle = wait_for_participants(participants, drain_deadline)
        @timer_service.wait_until_idle(drain_deadline)
        loop_idle = !loop_instance || loop_instance.wait_until_idle(drain_deadline)

        @lifecycle_mutex.synchronize do
          @state = :stopping unless @state == :failed
        end

        stop_deadline = monotonic_now + [cancel_grace.to_f, 0.2].max
        event_loop_status, pools_stopped, timers_idle, subsystem_error =
          shutdown_resources(loop_instance, deadline: stop_deadline)
        participant_error = @lifecycle_mutex.synchronize { @shutdown_participant_error }
        # A session still active at the initial drain deadline can finish
        # normally while pending deadlines are delivered during grace.
        loop_cleanup_complete = (loop_idle || event_loop_status == :terminated) &&
          (!loop_instance || !loop_instance.thread_alive?) &&
          event_loop_status != :cancel_timeout &&
          (!loop_instance || loop_instance.__receiver_cleanup_complete?)
        @shutdown_barriers = []
        @shutdown_barriers << :event_loop_incomplete unless loop_cleanup_complete
        @shutdown_barriers << :timer_delivery_incomplete unless timers_idle
        @shutdown_barriers << :subsystem_error if subsystem_error
        cleanup_complete = participants_idle && participant_error.nil? &&
          pools_stopped && @shutdown_barriers.empty?

        if cleanup_complete
          cleanup_complete = close_stopped_admissions && finalize_participants(participants)
        end
        failure = @lifecycle_mutex.synchronize { @failure } || subsystem_error
        runtime_outcome = if failure || event_loop_status == :failed
          @shutdown_barriers << :runtime_failure
          :failed
        else
          :terminated
        end

        result = ShutdownResult.new(
          runtime_outcome: runtime_outcome,
          cleanup_status: cleanup_complete ? :complete : :incomplete,
          event_loop_status: event_loop_status,
          task_registry_status: :empty,
          error: failure
        )

        @lifecycle_mutex.synchronize do
          @state = cleanup_complete ? runtime_outcome : :failed
          @shutdown_result = result
        end
        result
      end
    end

    # Explicit default reset may use a finalization already confirmed by
    # management. This read cannot initiate cleanup or call participants.
    # @api private
    def __deferred_cleanup_finalized?
      @shutdown_mutex.synchronize { @participant_finalization_complete == true }
    end

    # Recheck this stopped Runtime on an external management thread. An original
    # participant opts in with a nonblocking, read-only shutdown_cleanup_ready?
    # that affirms its closed admission and permanent resolution of prior work.
    # After positive physical and owner evidence, run deferred finalizers once.
    # @return [ShutdownManagementResult] a new report for this observation
    # @api public
    def reconcile_shutdown
      if event_loop_current?
        raise Phronomy::RuntimeShutdownReentrancyError, "shutdown reconciliation requires an external management thread"
      end

      @shutdown_mutex.synchronize do
        raise Phronomy::RuntimeShutdownError, "shutdown has not finished" unless @shutdown_result

        if @shutdown_result.cleanup_complete? || @participant_finalization_complete
          states = @shutdown_participants.transform_values { :finalized }
          return ShutdownManagementResult.new(@shutdown_result, [], states, {}, nil)
        end

        barriers = @shutdown_barriers.dup
        barriers << :workers_active unless @pool_registry.terminated?
        if @event_loop
          @event_loop.__finish_joined_receivers if @shutdown_result.event_loop_status == :cancel_timeout
          if @event_loop.__stopped_cleanup_verified?
            barriers.delete(:event_loop_incomplete)
          else
            barriers << :receiver_custody_unverified
          end
        end
        errors = {}
        participants = {}
        @shutdown_participants.each do |key, participant|
          participants[key] = if participant.respond_to?(:shutdown_cleanup_ready?)
            (participant.shutdown_cleanup_ready? == true) ? :ready : :pending
          else
            :unsupported
          end
        rescue => error
          errors[key] = error
          participants[key] = :error
        end
        barriers << :participants_pending unless participants.values.all?(:ready)
        barriers << :participant_failure if @shutdown_participant_error

        if barriers.empty?
          if !close_stopped_admissions(participants)
            barriers << :participants_pending
          elsif !finalize_participants(@shutdown_participants.values)
            barriers << :participant_failure
          end
        end
        ShutdownManagementResult.new(@shutdown_result, barriers, participants, errors, @shutdown_participant_error)
      end
    end

    private

    # Called with the lifecycle lock held; participants only close their gates.
    def begin_draining_participants
      @shutdown_participants.each_value do |participant|
        participant.begin_draining
      rescue => error
        record_participant_failure(error)
      end
    end

    # All gates are already closed. Wait without holding the lifecycle lock and
    # give every participant the same deadline, even if an earlier wait fails.
    def wait_for_participants(participants, deadline)
      participants.map do |participant|
        participant.wait_until_idle(deadline) == true
      rescue => error
        @lifecycle_mutex.synchronize { record_participant_failure(error) }
        false
      end.all?
    end

    # Close diagnostic admission only as part of an otherwise eligible final
    # release. The participant rechecks its leases under the admission lock;
    # an intervening reader keeps its owner and a later observation can retry.
    def close_stopped_admissions(states = nil)
      @shutdown_participants.all? do |key, participant|
        next true unless participant.respond_to?(:close_stopped_admission)
        next true if participant.close_stopped_admission(deferred: !states.nil?) == true
        states[key] = :pending if states
        false
      rescue => error
        @lifecycle_mutex.synchronize { record_participant_failure(error) }
        false
      end
    end

    # Finalize every participant even if one fails. Earlier releases are not
    # rolled back, and a failure prevents replacement of the default Runtime.
    def finalize_participants(participants)
      return @participant_finalization_complete unless @participant_finalization_complete.nil?

      # Both shutdown and later management hold the same shutdown mutex. Publish
      # the one-shot result before delivering an asynchronous interrupt to the
      # caller. A hook may already have released resources when it unwinds.
      Thread.handle_interrupt(Object => :never) do
        @participant_finalization_complete = Thread.handle_interrupt(Object => :immediate) do
          participants.map do |participant|
            participant.after_runtime_shutdown if participant.respond_to?(:after_runtime_shutdown)
            true
          rescue => error
            @lifecycle_mutex.synchronize { record_participant_failure(error) }
            false
          end.all?
        end
      rescue Exception => error # rubocop:disable Lint/RescueException
        interrupted = error
        raise
      ensure
        if @participant_finalization_complete.nil?
          @participant_finalization_complete = false
          failure = interrupted || Phronomy::RuntimeShutdownError.new("Runtime finalization exited without confirmation")
          @lifecycle_mutex.synchronize { record_participant_failure(failure) }
        end
      end
    end

    # Called with the lifecycle lock held. Failed hooks make cleanup uncertain.
    def record_participant_failure(error)
      @shutdown_participant_error ||= error
      @failure ||= error
      @state = :failed
    end

    def ensure_accepting_work!
      current_state = @lifecycle_mutex.synchronize { @state }
      return if %i[running draining].include?(current_state)

      raise Phronomy::RuntimeShutdownError,
        "Runtime is #{current_state}; new work is not accepted"
    end

    # EventLoop must keep delivering existing deadlines while accepted pool
    # operations drain. Its thread remains the only timer callback executor.
    # Future registrations beyond the shared budget make cleanup incomplete.
    def shutdown_resources(loop_instance, deadline:)
      error = nil
      pools_stopped = false
      timers_idle = false
      event_loop_status = :not_started
      begin
        pools_stopped = @pool_registry.shutdown(deadline: deadline)
      rescue => caught
        error ||= caught
      end
      begin
        timers_idle = @timer_service.wait_until_idle(deadline)
      rescue => caught
        error ||= caught
      end
      begin
        event_loop_status = loop_instance.stop_and_join(deadline: deadline) if loop_instance
      rescue => caught
        event_loop_status = :failed
        error ||= caught
      ensure
        begin
          timers_drained_on_shutdown = @timer_service.shutdown
          timers_idle &&= timers_drained_on_shutdown
        rescue => caught
          error ||= caught
        end
      end
      [event_loop_status, pools_stopped, timers_idle, error]
    end

    def validate_timeout!(value, name)
      return if value.is_a?(Numeric) && value >= 0

      raise ArgumentError, "#{name} must be a non-negative Numeric"
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
