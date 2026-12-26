# frozen_string_literal: true

module Phronomy
  # The caller supplies the refusal for each synchronous operation on this thread.
  # @api private
  module WaitPolicy
    KEY = :phronomy_wait_error_factory
    private_constant :KEY

    def self.blocking_forbidden?
      !Thread.current.thread_variable_get(KEY).nil?
    end

    # Result waits use their built-in keys and may proceed when already settled.
    # Other synchronous operations supply their own diagnostic label.
    def self.check!(operation)
      error_for = Thread.current.thread_variable_get(KEY)
      return unless error_for
      return if block_given? && !yield

      raise error_for.call(operation)
    end

    def self.without_blocking(error_for:)
      thread = Thread.current
      previous = thread.thread_variable_get(KEY)
      raise ArgumentError, "Wait error factory must be callable" unless error_for.respond_to?(:call)

      thread.thread_variable_set(KEY, error_for)
      yield
    ensure
      thread.thread_variable_set(KEY, previous)
    end
  end
end
