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

    def receiver = raise(NotImplementedError)
    def existing_receiver = raise(NotImplementedError)
    def registry = receiver.registry
    def existing_registry = existing_receiver&.registry
    def executing? = raise(NotImplementedError)
    def submit(**options, &operation) = raise(NotImplementedError)
    def compile_transitions(**definition) = raise(NotImplementedError)
    def build_session(**options) = raise(NotImplementedError)
    def register_observed_session(session, name:, &on_complete) = raise(NotImplementedError)
    def register_session(session, completion:) = raise(NotImplementedError)
    def retire_session(fsm_session_id:, error:) = raise(NotImplementedError)
    def subscribe_cancellation(token, &callback) = raise(NotImplementedError)
  end
end
