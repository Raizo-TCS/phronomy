# frozen_string_literal: true

require_relative "../common/managed_object"

require "securerandom"

module Phronomy
  # Event-driven execution wrapper for a single FSM session.
  #
  # The dispatcher serializes start and handle. Registration and posting
  # may come from outside the dispatcher and never advance the machine inline.
  # FSMSession owns FSM execution only; it does not own external AsyncResult handles,
  # activity tokens, callback correlation, or domain-specific stale-event policy.
  class FSMSession
    include Phronomy::ManagedObject

    class IdentityReservation
      attr_reader :fsm_session_id

      def initialize
        @fsm_session_id = SecureRandom.uuid.to_s.freeze
        @claimed = false
        @mutex = Mutex.new
      end

      def claim!
        @mutex.synchronize do
          raise Phronomy::Error, "FSMSession identity reservation already claimed" if @claimed

          @claimed = true
          @fsm_session_id
        end
      end
    end
    private_constant :IdentityReservation

    class EventSink
      include Phronomy::ManagedObject

      attr_reader :fsm_session_id

      def initialize(event_loop:)
        @event_loop = event_loop
        @fsm_session_id = nil
      end

      def bind!(fsm_session_id)
        raise Phronomy::Error, "FSMSession EventSink is already bound" if @fsm_session_id

        @fsm_session_id = fsm_session_id.to_s.freeze
        self
      end

      def post(type, payload = nil)
        raise Phronomy::Error, "FSMSession EventSink is not bound" unless @fsm_session_id

        event = Phronomy::Event.new(
          type: type,
          target_id: @fsm_session_id,
          payload: payload
        )
        @event_loop.post_to_session(event)
      end
    end

    attr_reader :id, :context, :event_sink

    # Returns the live current Workflow phase. During an active FSM transition
    # the tracker phase is authoritative; @current_state lags until
    # fire_and_advance! returns. Terminal persistence lifecycle is deliberately
    # separate from this logical Workflow phase.
    def current_state
      return @tracker.phase.to_sym if @tracker
      @current_state
    end

    # @api private
    def self.reserve_identity
      IdentityReservation.new
    end

    def initialize(
      context:,
      entry_point:,
      entry_actions:,
      auto_state_set:,
      declared_states:,
      wait_state_names:,
      external_events:,
      phase_machine_class:,
      recursion_limit:,
      event_loop:,
      recursion_limit_scope: :session,
      resume_event: nil,
      resume_phase: nil,
      require_resume_transition: false,
      stable_observer: nil,
      context_metadata: {},
      event_sink: nil,
      identity_reservation: nil,
      terminal_policy: nil
    )
      @id = if identity_reservation
        unless identity_reservation.is_a?(IdentityReservation)
          raise ArgumentError,
            "identity_reservation must come from FSMSession.reserve_identity"
        end
        identity_reservation.send(:claim!).to_s.freeze
      else
        SecureRandom.uuid.to_s.freeze
      end
      @event_sink = event_sink || EventSink.new(event_loop: event_loop)
      @event_sink.bind!(@id)
      @context_metadata = context_metadata.dup.freeze
      @ctx = context
      @context = context
      @entry_point = entry_point
      @entry_actions = entry_actions
      @auto_state_set = auto_state_set
      @declared_states = declared_states
      @wait_state_names = wait_state_names
      @external_events = external_events
      @phase_machine_class = phase_machine_class
      @recursion_limit = recursion_limit
      unless %i[session automatic_chain].include?(recursion_limit_scope)
        raise ArgumentError, "unknown recursion_limit_scope: #{recursion_limit_scope.inspect}"
      end
      @recursion_limit_scope = recursion_limit_scope
      @automatic_steps = 0
      @event_loop = event_loop
      @resume_event = resume_event
      @resume_phase = resume_phase
      @require_resume_transition = require_resume_transition
      @stable_observer = stable_observer
      @terminal_policy = terminal_policy
      @terminal_lifecycle_state = :running
      @pending_terminal_type = nil
      @pending_terminal_notify_stable = false
      @step = 0
      @done = false
      @current_state = nil
      @tracker = nil
    end

    # @api private
    def register(completion:, **options)
      @event_loop.register(self, completion: completion, **options)
    end

    # @api private
    def admitted? = @event_loop.admitted_session?(@id)

    # @api private
    def post(type, payload = nil, failure_message: nil)
      accepted = @event_sink.post(type, payload)
      raise RuntimeShutdownError, failure_message if !accepted && failure_message
      accepted
    end

    # The dispatcher decides when this session must yield to others.
    # @api private
    def dispatch_turn = @event_loop.__dispatch_turn

    def start
      if @resume_event
        @current_state = @resume_phase
        @tracker = build_tracker(@current_state)
        @tracker.context = @ctx
        fire_and_advance!(
          Phronomy::Event.new(
            type: @resume_event,
            target_id: @id,
            payload: nil
          ),
          require_transition: @require_resume_transition
        )
      else
        @current_state = @entry_point
        @tracker = build_tracker(@current_state)
        @tracker.context = @ctx
        run_initial_entry_actions!
        @tracker.context = @ctx
        advance_or_halt
      end
    rescue => error
      handle_operation_error(error)
    ensure
      # The session owns its context between events. A tracker retained by the
      # state-machine library or VM must not retain that live context as well.
      @tracker.context = nil if @tracker
    end

    def handle(event)
      return if @done

      if @terminal_policy&.handles?(event)
        handle_terminal_event(event)
        return
      end

      # Once a terminal decision is pending, ordinary events cannot advance
      # the state machine. Only the injected policy can permit terminalization.
      return unless @terminal_lifecycle_state == :running

      context_disposition = apply_context_event(event)
      return if context_disposition == :consume

      if context_disposition &&
          !has_external_event_from?(@current_state, event.type)
        return
      end

      fire_and_advance!(event)
    rescue => error
      handle_operation_error(error)
    ensure
      # fire_and_advance! rebinds the context for the next accepted transition.
      @tracker.context = nil if @tracker
    end

    private

    attr_reader :terminal_lifecycle_state

    def run_initial_entry_actions!
      Array(@entry_actions[@current_state]).each do |callable|
        result = callable.call(@ctx)
        apply_synchronous_action_result!(result, @current_state)
      end
    end

    def apply_synchronous_action_result!(result, state_name)
      if result.is_a?(Phronomy::AsyncResult)
        raise Phronomy::InvalidAsyncEntryActionError,
          "Entry action for state #{state_name.inspect} returned Phronomy::AsyncResult. " \
          "Start the asynchronous operation, register its callback/listener, " \
          "and return the WorkflowContext or nil."
      end

      if _fsm_context?(result)
        @ctx = result
        @context = result
        apply_context_metadata!
      end
    end

    def apply_context_event(event)
      return false unless @ctx.respond_to?(:handle_fsm_event)

      result = @ctx.handle_fsm_event(event)
      return :consume if result == :consume

      if _fsm_context?(result)
        @ctx = result
        @context = result
        apply_context_metadata!
        @tracker.context = @ctx
        true
      else
        !!result
      end
    end

    def fire_and_advance!(event, require_transition: false)
      automatic = event.type == :state_completed
      exhausted = if @recursion_limit_scope == :automatic_chain
        automatic && @automatic_steps >= @recursion_limit
      else
        @step >= @recursion_limit
      end
      if exhausted
        raise Phronomy::RecursionLimitError,
          "Recursion limit (#{@recursion_limit}) exceeded"
      end

      @tracker.context = @ctx
      clear_selected_transition!
      @tracker.current_event = event if @tracker.respond_to?(:current_event=)
      transitioned = fire_event!(@tracker, event.type, @current_state)
      unless transitioned
        raise ArgumentError, "Event #{event.type.inspect} was rejected at #{@current_state.inspect}" if require_transition
        return
      end

      @ctx = @tracker.context
      @context = @ctx
      apply_context_metadata!
      @current_state = @tracker.phase.to_sym
      @step += 1
      # Only an accepted external transition starts a fresh automatic chain.
      # Consumed/stale events and events with no transition cannot reset it.
      @automatic_steps = automatic ? @automatic_steps + 1 : 0
      advance_or_halt
    ensure
      @tracker.current_event = nil if @tracker&.respond_to?(:current_event=)
      clear_selected_transition!
    end

    def clear_selected_transition!
      return unless @tracker

      if @tracker.respond_to?(:selected_transition_action=)
        @tracker.selected_transition_action = nil
      end
      if @tracker.respond_to?(:selected_transition_metadata=)
        @tracker.selected_transition_metadata = nil
      end
    end

    def advance_or_halt
      return finish! if @current_state == FSMProtocol::FINISH

      # A wait state is the logical end of this Workflow execution segment. Its
      # public stable-state notification is therefore part of terminalization
      # and, for durable Workflows, must not escape before the durable barrier.
      if @wait_state_names.include?(@current_state)
        halt!
        return
      end

      if @auto_state_set.key?(@current_state)
        notify_stable_state!
        post_session_event(:state_completed)
        return
      end

      if has_external_event_from?(@current_state)
        notify_stable_state!
        return
      end

      unless @declared_states.include?(@current_state)
        raise ArgumentError, "State #{@current_state.inspect} is not defined"
      end

      # A declared state with no outgoing transition is also a logical terminal
      # boundary. Preserve its stable-state notification, but for durable
      # Workflows publish it only after the terminal save succeeds.
      finish!(notify_stable: true)
    end

    def notify_stable_state!
      return unless @stable_observer

      @stable_observer.call(
        {
          state: @current_state,
          context: @ctx
        }
      )
    end

    def post_session_event(type, payload = nil)
      return if post(type, payload)

      raise Phronomy::RuntimeShutdownError, "EventLoop rejected #{type.inspect} for FSMSession #{@id}"
    end

    def finish!(notify_stable: false)
      request_terminal!(
        :finished,
        phase: FSMProtocol::FINISH,
        notify_stable: notify_stable
      )
    end

    def halt!
      request_terminal!(:halted, phase: @current_state, notify_stable: true)
    end

    def request_terminal!(terminal_type, phase:, notify_stable:)
      return if @done || @terminal_lifecycle_state != :running

      apply_context_metadata!(phase: phase)
      @pending_terminal_type = terminal_type
      @pending_terminal_notify_stable = notify_stable
      unless @terminal_policy
        complete_terminal!(terminal_type)
        return
      end

      @terminal_lifecycle_state = :awaiting_terminal
      @terminal_policy.start(
        terminal_type: terminal_type,
        context: @ctx,
        event_sink: @event_sink
      )
    rescue => error
      finish_with_error(error)
    end

    def handle_terminal_event(event)
      return unless @terminal_lifecycle_state == :awaiting_terminal

      decision = @terminal_policy.decision_for(event)
      case decision.action
      when :complete
        return finish_with_error(@pending_operation_error) if @pending_terminal_type == :error
        complete_terminal!(@pending_terminal_type)
      when :fail
        finish_with_error(decision.error)
      when :retire
        retire_without_result!(decision.error)
      else
        raise Phronomy::Error,
          "unknown FSM terminal decision: #{decision.action.inspect}"
      end
    end

    def retire_without_result!(error)
      @done = true
      @terminal_lifecycle_state = :retired
      post_recovery_required_event(error)
    end

    def complete_terminal!(terminal_type)
      @terminal_lifecycle_state =
        (terminal_type == :halted) ? :halted : :completed
      # Keep the error path open until the observer returns successfully.
      notify_stable_state! if @pending_terminal_notify_stable
      @done = true
      post_terminal_event(terminal_type, @ctx)
    end

    def handle_operation_error(error)
      return finish_with_error(error) unless @terminal_lifecycle_state == :running &&
        @terminal_policy.respond_to?(:start_failure)
      @terminal_lifecycle_state = :awaiting_terminal
      @pending_terminal_type = :error
      @pending_operation_error = error
      @terminal_policy.start_failure(error: error, context: @ctx, event_sink: @event_sink)
    rescue => failure
      finish_with_error(failure)
    end

    def finish_with_error(error)
      return if @done

      @done = true
      @terminal_lifecycle_state = :error
      post_terminal_event(:error, error)
    end

    def post_recovery_required_event(error)
      accepted = @event_loop.post(
        Phronomy::Event.new(
          type: :recovery_required,
          target_id: Phronomy::Event::SYSTEM_CHANNEL_ID,
          payload: {fsm_session_id: @id, error: error}
        )
      )
      return if accepted

      @terminal_policy.retirement_refused(error) if @terminal_policy.respond_to?(:retirement_refused)
      Phronomy::RuntimeSettings.current.logger&.warn(
        "[Phronomy::FSMSession] EventLoop rejected recovery-required event for #{@id}"
      )
    end

    def post_terminal_event(type, result)
      accepted = @event_loop.post(
        Phronomy::Event.new(
          type: type,
          target_id: Phronomy::Event::SYSTEM_CHANNEL_ID,
          payload: {fsm_session_id: @id, result: result}
        )
      )
      return if accepted

      if @terminal_policy.respond_to?(:delivery_refused)
        @terminal_policy.delivery_refused(Phronomy::RuntimeShutdownError.new(
          "EventLoop rejected terminal notification for #{@id}"
        ))
      end
      Phronomy::RuntimeSettings.current.logger&.warn(
        "[Phronomy::FSMSession] EventLoop rejected terminal event " \
          "#{type.inspect} for #{@id}"
      )
    end

    def apply_context_metadata!(phase: nil)
      return unless @ctx.respond_to?(:set_graph_metadata)

      metadata = @context_metadata
      metadata = metadata.merge(phase: phase) unless phase.nil?
      @ctx.set_graph_metadata(**metadata)
    end

    def fire_event!(tracker, event_name, from_state)
      unless tracker.respond_to?(event_name)
        raise ArgumentError,
          "Unknown FSM event #{event_name.inspect} for state #{from_state.inspect}"
      end

      return true if tracker.public_send(event_name)

      return false if has_external_event_from?(from_state, event_name)

      raise ArgumentError,
        "Transition from #{from_state.inspect} via event #{event_name.inspect} failed. " \
        "The event is not declared for the current state."
    end

    def has_external_event_from?(state, event_name = nil)
      events = event_name ? {event_name => @external_events[event_name]} : @external_events
      events.any? do |_name, transitions|
        Array(transitions).any? { |transition| transition[:from] == state }
      end
    end

    def build_tracker(from_state)
      machine = @phase_machine_class.new
      machine.instance_variable_set(:@phase, from_state.to_s)
      machine
    end

    def _fsm_context?(object)
      object.respond_to?(:set_graph_metadata)
    end
  end
end
