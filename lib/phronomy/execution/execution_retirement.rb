# frozen_string_literal: true

module Phronomy
  # Neutral completion-custody message. Accepting this exact message means the
  # receiver retained responsibility before its transport waiter is detached.
  # It does not establish a domain outcome or authorize domain-owner release.
  # @api private
  class ExecutionRetirement
    Acceptance = Data.define(:retirement)

    attr_reader :reason, :error

    def initialize(reason:, error: nil)
      @reason = reason
      @error = error
      freeze
    end

    def acceptance
      Acceptance.new(retirement: self)
    end

    def accepted_by?(value)
      value.is_a?(Acceptance) && value.retirement.equal?(self)
    end
  end
end
