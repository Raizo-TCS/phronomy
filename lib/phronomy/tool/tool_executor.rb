# frozen_string_literal: true

module Phronomy
  module Tool
    # Executes short cooperative calls inline. For offloaded calls the caller
    # chooses how to submit the work and supplies its completion handle.
    # @api private
    module ToolExecutor
      # @api private
      def self.call_async(
        tool:,
        args:,
        cancellation_token: nil,
        synchronous_call: tool.method(:call)
      )
        mode = tool.class.execution_mode

        case mode
        when :cooperative
          task = Phronomy::AsyncResult.deferred(name: "tool-#{tool.name}")
          begin
            task.complete(
              synchronous_call.call(args, cancellation_token: cancellation_token)
            )
          rescue => error
            task.fail(error)
          end
          task
        when :offloaded
          yield build_work(synchronous_call, args, cancellation_token)
        else
          raise Phronomy::ConfigurationError,
            "unknown Tool execution_mode: #{mode.inspect}"
        end
      end

      # Build the worker callable outside the frame that holds the submission
      # block so queued work cannot keep that block's owner alive.
      # @api private
      def self.build_work(synchronous_call, args, cancellation_token)
        -> { synchronous_call.call(args, cancellation_token: cancellation_token) }
      end
      private_class_method :build_work
    end
  end
end
