# frozen_string_literal: true

module Phronomy
  # Binds a caller-defined state machine, event delivery and timers to one
  # runtime. The binding is ready to post before registration can start work.
  # @api private
  class EventLoopSessionBinding
    def initialize(runtime:, context:, entry_point:, entry_actions:, declared_states:,
      external_events:, phase_machine_class:)
      @loop = runtime.event_loop
      @timers = runtime.__timer_queue
      @session = FSMSession.new(context: context, entry_point: entry_point, entry_actions: entry_actions,
        auto_state_set: {}, declared_states: declared_states, wait_state_names: [],
        external_events: external_events, phase_machine_class: phase_machine_class,
        recursion_limit: 32, recursion_limit_scope: :automatic_chain, event_loop: @loop)
    end

    def register(completion:, on_rejected:)
      @loop.register(@session, completion: completion, admission: true, on_rejected: on_rejected)
    end

    def admitted? = @loop.admitted_fsm_session?(@session.id)

    def dispatch_turn = @loop.__dispatch_turn

    def post(type, payload, failure_message: nil)
      accepted = @session.event_sink.post(type, payload)
      raise RuntimeShutdownError, failure_message if !accepted && failure_message
      accepted
    end

    def after(seconds, &callback)
      @timers.schedule(seconds: seconds, &callback)
      -> { @timers.cancel(callback) }
    end
  end
end
