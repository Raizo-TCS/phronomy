# frozen_string_literal: true

module Phronomy
  # Owns cancellation and deadline subscriptions through the observed result's lifetime.
  # Operations share cancellation through the token.
  # @api private
  class ExecutionControls
    attr_reader :token

    def self.attach(result, context:, cancellation_token:)
      controls = new(context: context, cancellation_token: cancellation_token)
      controls.bind(result)
      controls
    rescue
      controls&.close
      raise
    end

    def initialize(context:, cancellation_token:, timers: nil)
      @scope = context&.__execution_scope
      @subscriptions = Concurrency::Subscriptions.new(timers: timers || Execution)
      @token = context ? Concurrency::CancellationToken.new : cancellation_token
      return unless context

      # A completed owner can release its timers. Reject a late start before
      # subscribing to any deadline, and recheck after concurrent registration.
      if @scope && !@scope.__open?
        @token.cancel!
        return
      end

      [context.cancellation_token, cancellation_token].compact.uniq.each do |source|
        @subscriptions.cancellation(source) { @token.cancel! }
      end
      if !@scope && context.deadline
        @subscriptions.after(context.deadline.remaining_seconds) { @token.cancel! }
      end
      @token.cancel! if @scope && !@scope.__open?
    rescue
      close
      raise
    end

    # Check at the receiving runner, after asynchronous delivery. An already
    # closed scope must not acquire the domain's admission slot or start I/O.
    def check_start!
      if @scope && (!@scope.__open? || @token&.cancelled?)
        raise @scope.__cancellation_error
      end
    end

    def bind(result, track_completion: true)
      result.__bind_execution(@scope)
      track(result) if track_completion
      result
    end

    def track(result)
      @subscriptions.result(result) { close }
      result
    end

    def close
      @subscriptions&.close
    end

    def self.effective_timeout_token(context)
      return context.cancellation_token if context.cancellation_token
      return nil unless context.deadline

      token = Concurrency::CancellationToken.new
      subscriptions = Concurrency::Subscriptions.new
      subscriptions.cancellation(token) { subscriptions.close }
      subscriptions.after(context.deadline.remaining_seconds) { token.cancel! }
      token
    end
  end
end
