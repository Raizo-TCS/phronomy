# frozen_string_literal: true

module Phronomy
  # Workflow-owned connection requirements. Progress, admission and durable
  # outcome interpretation remain in Workflow; composition selects transport.
  # @api private
  class WorkflowExecutionEnvironment
    class << self
      def install_provider(provider)
        raise ArgumentError, "Workflow execution provider must be callable" unless provider.respond_to?(:call)
        @provider = provider
      end

      def current
        @provider&.call || raise(Phronomy::ConfigurationError, "Workflow execution environment has not been configured")
      end
    end

    def registry = receiver.registry
    def existing_registry = existing_receiver&.registry
  end
end
