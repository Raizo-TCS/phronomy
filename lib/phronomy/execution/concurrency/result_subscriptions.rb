# frozen_string_literal: true

module Phronomy
  module Concurrency
    # Completion and explicit-cancellation subscriptions. No timer acquisition.
    # @api private
    class ResultSubscriptions
      def initialize
        @mutex = Mutex.new
        @closed = false
        @cleanup = []
      end

      def add(&cleanup)
        dispose = @mutex.synchronize do
          if @closed
            true
          else
            @cleanup << cleanup
            false
          end
        end
        cleanup.call if dispose
      end

      def result(result, &callback)
        result.on_complete(&callback)
        add { result.__unsubscribe(callback) }
      end

      # Own the lifetime of explicit-cancellation notifications only. An elapsed
      # deadline is not promoted to a notification here. close can race delivery:
      # a callback already taken by cancel! may still run, as with the token API.
      # Registration may deliver inline and close this collection before add;
      # add then immediately disposes the completed registration.
      # @api private
      def explicit_cancellation(token, &callback)
        return unless token

        token.on_cancel(&callback)
        add { token.send(:unregister_cancel_callback, callback) }
      end

      def cancellation(token, &callback)
        watch_cancellation(token, callback)
      end

      # Claim delivery under the lock, then allow the callback to close the
      # collection or post to another thread without holding the lock.
      def once(&callback)
        lambda do
          action = @mutex.synchronize { callback.tap { callback = nil } }
          action&.call
        end
      end

      def close
        cleanup = @mutex.synchronize do
          return if @closed

          @closed = true
          current = @cleanup
          @cleanup = []
          current
        end
        cleanup.each(&:call)
      end

      private

      def watch_cancellation(token, callback)
        return unless token

        notify = once(&callback)
        explicit_cancellation(token, &notify)
        if token.cancelled?
          notify.call
        elsif block_given?
          yield notify
        end
      end
    end
  end
end
