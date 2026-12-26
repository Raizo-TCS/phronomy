# frozen_string_literal: true

module Phronomy
  module Agent
    # Keeps the session open while its original Agent owner saves the result.
    # Apply the result only after session completion or an accepted transfer.
    # @api private
    class AgentTerminalPolicy
      def initialize(environment:)
        @environment = environment
      end

      # The existing Agent coordinator owns all writes and recovery.
      def observe(finish)
        @prepare = finish
        method(:session_closed)
      end

      def start(terminal_type:, context:, event_sink:)
        begin_save(context, event_sink, nil)
      end

      def start_failure(error:, context:, event_sink:)
        begin_save(context, event_sink, error)
      end

      def handles?(event)
        event.type == :agent_save_observed
      end

      def decision_for(event)
        raise Phronomy::Error, "Foreign Agent observation" unless @publish && event.payload.equal?(@decision)
        @decision
      end

      # An exception is never evidence that storage rejected the write.
      # Transfer uncertain work to the original Agent receiver.
      def receive_retirement(session_id, retirement)
        return acknowledge(session_id, retirement) if @retirement
        receipt = adopt(session_id, retirement)
        raise Phronomy::Error, "Agent retirement not accepted" unless retirement.accepted_by?(receipt)
        receipt
      rescue => error
        retirement_refused(error)
        raise
      end

      def acknowledge(session_id, retirement)
        retirement.acceptance if waiting_for?(session_id) && @retirement.equal?(retirement)
      end

      def waiting_for?(id)
        @sink && @sink.fsm_session_id == id
      end

      def deliver(error, &publish)
        raise Phronomy::Error, "Duplicate save observation" if @publish
        @publish = publish
        @decision = Phronomy::TerminalDecision.new(action: error ? :retire : :complete, error: error)
        @sink.post(:agent_save_observed, @decision)
      end

      def delivery_refused(failure)
        @delivery_error = failure
        retirement_refused(@delivery_error) unless request_transfer
      end

      def request_transfer
        @environment.retire_session(fsm_session_id: @sink.fsm_session_id, error: @delivery_error)
      end

      def retirement_refused(error)
        @delivery_error ||= error
        registry = @environment.registry
        owner = registry.terminal_operation(@execution_id)
        return unless owner && registry.owns_terminal_operation?(owner) && owner.fsm_session_id == @sink.fsm_session_id
        @waiting = owner
        @waiting.await_transfer(self, @decision.error || @delivery_error)
      end

      private

      def begin_save(context, event_sink, error)
        @sink = event_sink
        @execution_id = context.execution_id
        prepare = @prepare
        @prepare = nil
        prepare.call(context, error)
      end

      def session_closed(context, error)
        # Engine may close a session before its terminal policy starts. Once
        # the owner takes the save, shutdown must never start it a second time.
        return @prepare.call(context, error) if @prepare
        return unless @publish
        if @retirement && !context.equal?(@retirement)
          raise Phronomy::Error, "Agent retirement receipt does not match its session"
        end
        @waiting ? @waiting.confirm_transfer(self) : @publish.call(@delivery_error)
      ensure
        @prepare = @sink = @publish = @decision = @waiting = @retirement = @delivery_error = nil
      end

      def adopt(session_id, retirement)
        registry = @environment.registry
        state = registry.agent_execution_state(@execution_id)
        raise Phronomy::Error, "No matching original owner" unless state && state.fsm_session_id == session_id &&
          state.invocation.save_boundary.equal?(self) && @publish
        registry.mark_agent_execution_admission(state.agent.agent_id,
          execution_id: @execution_id, state: :recovery_required)
        @retirement = retirement
        retirement.acceptance
      end
    end
  end
end
