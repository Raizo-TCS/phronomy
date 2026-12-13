# frozen_string_literal: true

module Phronomy
  # Concrete EventLoop transport and lifecycle registration for execution state.
  # @api private
  class ExecutionReceiverBinding
    # Composition selects which receivers also manage stopped execution state.
    # @api private
    class Registry
      def initialize(stopped_receivers:)
        @stopped_receivers = stopped_receivers.dup.freeze
      end

      def receiver(receiver_class, event_loop)
        event_loop.__execution_receiver(key: receiver_class) || begin
          channel = ExecutionReceiverBinding.new(event_loop)
          if @stopped_receivers.include?(receiver_class)
            receiver = receiver_class.new(channel: channel, stopped_execution: StoppedExecution.new(event_loop))
            cleanup_ready = receiver.method(:stopped_cleanup_ready_locked?)
          else
            receiver = receiver_class.new(channel: channel)
          end
          event_loop.__register_execution_receiver(key: receiver_class, receiver: receiver, cleanup_ready: cleanup_ready)
        end
      end

      def existing_receiver(receiver_class, runtime)
        runtime.__event_loop_if_initialized&.__execution_receiver(key: receiver_class)
      end
    end

    # A separate connection to the dispatcher that owned the stopped work.
    # @api private
    class StoppedExecution
      def initialize(event_loop)
        @event_loop = event_loop
      end

      def workers_quiescent? = @event_loop.__stopped_workers_quiescent?

      def transfer_session(receiver, session_id, operation, &block)
        @event_loop.__transfer_stopped_session(receiver, session_id, operation, &block)
      end
    end

    def initialize(event_loop)
      @event_loop = event_loop
    end

    def bound_to?(owner) = @event_loop.equal?(owner)
    def current? = @event_loop.current?

    def synchronize(&block)
      @event_loop.__synchronize_execution_state(&block)
    end

    def admit(receiver, &block)
      @event_loop.__admit_execution(receiver, &block)
    end

    def post(receiver, message, admission:, completion:)
      @event_loop.__post_execution(receiver, message, admission: admission, completion: completion)
    end

    def route(receiver, type:, payload:)
      @event_loop.__route_execution_event(receiver) do
        target = yield
        target && Phronomy::Event.new(type: type, target_id: target, payload: payload)
      end
    end
  end
end
