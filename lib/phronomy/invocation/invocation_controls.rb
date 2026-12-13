# frozen_string_literal: true

module Phronomy
  # Keep the nominal public type check at the invocation boundary.
  # @api private
  class InvocationControls < ExecutionControls
    def self.validate_context!(invocation_context)
      if !invocation_context.nil? && !invocation_context.is_a?(InvocationContext)
        raise TypeError, "invocation_context must be a Phronomy::InvocationContext or nil"
      end
    end

    def initialize(invocation_context:, cancellation_token:)
      self.class.validate_context!(invocation_context)
      super
    end
  end
end
