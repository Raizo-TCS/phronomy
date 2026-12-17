# frozen_string_literal: true

module Phronomy
  # Shared execution contracts and immutable position records.
  # @api public
  class Execution
    # A shallow immutable input-position record. Application values are retained
    # by reference; they are neither copied nor frozen by this record.
    # @api public
    class Outcome < Struct.new(:index, :status, :value, :error)
      def initialize(**fields)
        super
        freeze
      end
    end

    # Composition installs the mechanism. Public values and settled results do
    # not access it; only scheduling/submission requires a configured backend.
    class << self
      attr_writer :backend_provider, :runner_provider

      # @api private
      def runner
        @runner_provider&.call || raise(ConfigurationError, "Execution runner has not been configured")
      end

      # Submit one operation, preserving the accepted result and its identity.
      # @api private
      def submit_blocking(context: nil, cancellation_token: nil, timeout: nil, &operation)
        if context
          controls = ExecutionControls.new(context: context,
            cancellation_token: cancellation_token)
        end
        result = begin
          submit(admission: :immediate, timeout: timeout,
            cancellation_token: controls ? controls.token : cancellation_token, &operation)
        rescue => error
          AsyncResult.failed(error, name: "admission-failed")
        end
        controls ? controls.bind(result) : result
      rescue => error
        controls&.close
        AsyncResult.failed(error, name: "binding-failed")
      end

      # Submit once through a destination selected by the caller or composition.
      # :wait_up_to uses admission_timeout to limit the wait for acceptance.
      # timeout is the separate deadline for the submitted operation.
      # @api private
      def submit(submitter: nil, admission: :wait, admission_timeout: nil,
        timeout: nil, cancellation_token: nil, on_rejected: nil, &operation)
        raise ArgumentError, "Execution.submit requires a block" unless operation
        submit_with_rejection_evidence(submitter || backend, admission: admission,
          admission_timeout: admission_timeout, timeout: timeout,
          cancellation_token: cancellation_token, on_rejected: on_rejected, &operation)
      end

      # Support for the callback allows it to be passed to the submitter.
      # Only a delivered callback proves rejection. Never retry a failed submission.
      # @api private
      def submit_with_rejection_evidence(submitter, admission:, admission_timeout: nil,
        timeout: nil, cancellation_token: nil, on_rejected: nil, &operation)
        options = {
          admission: admission,
          admission_timeout: admission_timeout,
          timeout: timeout,
          cancellation_token: cancellation_token
        }.compact
        if on_rejected && submitter.respond_to?(:supports_submission_rejection?) &&
            submitter.supports_submission_rejection? == true &&
            submitter.method(:submit).parameters.any? { |kind, name|
              kind == :keyrest || ([:key, :keyreq].include?(kind) && name == :on_rejected)
            }
          options[:on_rejected] = on_rejected
        end
        submitter.submit(**options, &operation)
      end

      def after(seconds, &callback)
        raise ArgumentError, "Execution.after requires a block" unless callback
        backend.after(seconds, &callback)
      end

      private

      def backend
        @backend_provider&.call || raise(ConfigurationError, "Execution backend has not been configured")
      end
    end
  end
end
