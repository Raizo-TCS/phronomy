# frozen_string_literal: true

module Phronomy
  # Composition supplies a lazy destination shared by submission and deadlines.
  # Timer-only callers need just #after and the removal callback it returns.
  # @api private
  module ExecutionDestination
    class << self
      attr_accessor :provider

      def current
        @provider&.call || raise(ConfigurationError, "Execution backend has not been configured")
      end

      def after(seconds, &callback)
        current.after(seconds, &callback)
      end
    end
  end
end
