# frozen_string_literal: true

module Phronomy
  # Session operations shared by environments bound to a Runtime. Each
  # environment supplies register_session with its own receiver and handlers.
  # @api private
  module EventLoopSessions
    def register_observed_session(session, name:, &on_complete)
      source = Phronomy::AsyncResult.deferred(name: name)
      source.on_complete(&on_complete)
      register_session(session, completion: source)
    end

    def retire_session(fsm_session_id:, error:)
      @runtime.__event_loop_if_initialized&.post(Phronomy::Event.new(
        type: :recovery_required, target_id: Phronomy::EventLoop::SYSTEM_CHANNEL_ID,
        payload: {fsm_session_id: fsm_session_id, error: error}
      )) || false
    end
  end
end
