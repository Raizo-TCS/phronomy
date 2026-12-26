# frozen_string_literal: true

module Phronomy
  # Keep the nominal public type check at the invocation boundary.
  # @api private
  class InvocationControls < ExecutionControls
    def self.validate_context!(context)
      if !context.nil? && !context.is_a?(InvocationContext)
        raise TypeError, "invocation_context must be a Phronomy::InvocationContext or nil"
      end
    end

    def initialize(context:, cancellation_token:, timers: nil)
      self.class.validate_context!(context)
      super
    end
  end
end
