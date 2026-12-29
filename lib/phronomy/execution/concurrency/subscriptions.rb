# frozen_string_literal: true

module Phronomy
  module Concurrency
    # Deadline and explicit cancellation compete for the same notification.
    # @api private
    class Subscriptions < ResultSubscriptions
      def initialize(timers: nil)
        super()
        @timers = timers || ExecutionDestination
      end

      def cancellation(token, &callback)
        watch_cancellation(token, callback) do |notify|
          # Expiry during registration must deliver immediately, not skip the timer.
          remaining = token.remaining_monotonic_seconds
          after(remaining, &notify) if remaining
        end
      end

      def after(seconds, &callback)
        if seconds <= 0
          callback.call
          return
        end
        add(&@timers.after(seconds, &callback))
      end
    end
  end
end
