# frozen_string_literal: true

module Phronomy
  module Tool
    # Routes Tool work according to the Tool execution contract.
    #
    # Both execution modes return {Phronomy::AsyncResult}; only the execution mechanism
    # differs.
    #
    # :cooperative Tool calls execute inline and must return quickly. call_async
    # wraps their result in an already-settled AsyncResult and never consumes an
    # OffloadPool worker.
    #
    # :offloaded Tool calls route synchronous work through OffloadPool, whose
    # caller-facing completion handle is also an AsyncResult. Phronomy does not distinguish
    # whether the reason is blocking I/O, CPU-bound work, or another long
    # synchronous operation.
    #
    # @api private
    module ToolExecutor
      # @api private
      def self.call_async(
        tool:,
        args:,
        cancellation_token: nil,
        config: {},
        submitter: Phronomy::Execution,
        on_full: :raise,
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
          work = -> { synchronous_call.call(args, cancellation_token: cancellation_token) }
          if submitter.equal?(Phronomy::Execution)
            admission = {raise: :immediate, timeout: :wait_up_to}.fetch(on_full, :wait)
            Phronomy::Execution.submit(admission: admission,
              cancellation_token: cancellation_token, &work)
          else
            submitter.submit(cancellation_token: cancellation_token, on_full: on_full, &work)
          end
        else
          raise Phronomy::ConfigurationError,
            "unknown Tool execution_mode: #{mode.inspect}"
        end
      end
    end
  end
end
