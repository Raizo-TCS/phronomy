# frozen_string_literal: true

module Phronomy
  # Internal lifecycle/delivery contract for feature-owned execution state.
  # A receiver belongs to one EventLoop for its entire lifetime.
  # Normal mutation and delivery run only on that owner. idle?
  # runs under its lifecycle lock and must not acquire that lock again.
  # shutdown runs on the failing owner or exclusively after it joins.
  # @api private
  class EventLoopReceiver
    # One lookup always targets the Runtime that created the connection.
    # Candidate construction is side-effect free. Registration selects one
    # receiver (and its records) under the loop's lifecycle lock.
    # @api private
    class Registry
      def initialize(runtime:)
        @runtime = runtime
      end

      def fetch_or_register(receiver_class)
        loop = @runtime.event_loop
        loop.__execution_receiver(key: receiver_class) || begin
          receiver = receiver_class.new(channel: EventLoopChannel.new(loop))
          cleanup_ready = receiver.method(:stopped_cleanup_ready_locked?) if receiver.respond_to?(:stopped_cleanup_ready_locked?)
          loop.__register_execution_receiver(key: receiver_class, receiver: receiver, cleanup_ready: cleanup_ready)
        end
      end

      def find(receiver_class)
        @runtime.__event_loop_if_initialized&.__execution_receiver(key: receiver_class)
      end
    end

    def initialize(channel:)
      @channel = channel
    end

    def __bound_to?(owner)
      @channel.bound_to?(owner)
    end

    def idle?
      raise NotImplementedError
    end

    def deliver(message)
      raise NotImplementedError
    end

    def shutdown(error:)
      raise NotImplementedError
    end

    def post(message, admission: false, completion: nil)
      @channel.post(self, message, admission: admission, completion: completion)
    end

    private

    def synchronize(&block)
      @channel.synchronize(&block)
    end

    def admit(&block)
      @channel.admit(self, &block)
    end

    # Resolve a live routing target atomically with delivery. The channel owns
    # the transport envelope; domain receivers return only a target identity.
    def route_event(type:, payload: nil, &block)
      @channel.route(self, type: type, payload: payload, &block)
    end

    def assert_serial_owner!
      return if @channel.current?

      raise Phronomy::Error,
        "Live execution state may only be mutated by its serial owner"
    end
  end
end
