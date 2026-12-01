# frozen_string_literal: true

module Phronomy
  module Tools
    # A shutdown participant for one Runtime. A reservation covers the entire
    # lifetime of an SDK transport, including discovery before a Tool exists.
    # @api private
    class McpTransportRegistry
      CAPACITY = 100
      Entry = Struct.new(:scope, :generation, :purpose, :state, :transport,
        :primary_error, :cleanup_error, :session_id, :http_status, :transfer)
      private_constant :Entry

      class << self
        attr_accessor :provider, :lookup
      end

      def initialize(&submit)
        @submit = submit
        @mutex = Mutex.new
        @changed = ConditionVariable.new
        @entries = {}
        @generation = 0
        @draining = false
      end

      def check_admission!
        @mutex.synchronize { ensure_accepting! }
      end

      def cleanup_handle(server_origin:)
        Mcp::CleanupHandle.new(self, @mutex, server_origin: server_origin)
      end

      def acquire(scope, purpose)
        # SDK construction allocates a handle; connect starts the transport.
        # Defer asynchronous exceptions until its generation can own that handle.
        Thread.handle_interrupt(Object => :never) do
          entry = @mutex.synchronize do
            ensure_accepting!
            if @entries.size >= CAPACITY
              raise Phronomy::BackpressureError, "MCP transport capacity is exhausted"
            end
            @generation += 1
            @entries[@generation] = Entry.new(scope: scope, generation: @generation,
              purpose: purpose, state: :reserved)
          end
          published = false
          begin
            transport = yield(entry)
            @mutex.synchronize do
              entry.transport = transport
              entry.state = :open
            end
            published = true
            entry
          ensure
            forget(entry) unless published
          end
        end
      end

      def close(entry, primary_error:, async: false)
        @mutex.synchronize do
          raise Phronomy::ToolError, "MCP transport is already detached" unless entry.state == :open
          entry.primary_error = primary_error
          entry.state = :queued
        end
        if async
          begin
            @submit.call { run_close(entry) }
          rescue
            # A submitter can raise even after dispatch. Both paths must win
            # the same claim before touching the transport.
            run_close(entry)
          end
        else
          run_close(entry)
        end
      end

      def finish_queued(scope, generation)
        entry = @mutex.synchronize { @entries[generation] }
        return false unless entry && entry.scope.equal?(scope)
        run_close(entry)
      end

      def pending(scope)
        origin = scope.server_origin
        @mutex.synchronize do
          @entries.values.filter_map do |entry|
            next unless entry.scope.equal?(scope)
            {generation: entry.generation, purpose: entry.purpose, state: entry.state,
             server_origin: origin, transport_id: entry.transport&.object_id, primary_error: entry.primary_error,
             cleanup_error: entry.cleanup_error, http_status: (entry.http_status if entry.state == :failed)}.freeze
          end.freeze
        end
      end

      def handles
        @mutex.synchronize { @entries.values.map(&:scope).uniq.freeze }
      end

      def offer(scope, generation, receiver)
        raise ArgumentError, "a transfer receiver is required" unless receiver
        origin = scope.server_origin
        transfer = @mutex.synchronize do
          entry = @entries[generation]
          unless entry&.scope.equal?(scope) && entry.state == :failed
            raise Phronomy::ToolError, "Only a finished, failed transport close can transfer"
          end
          entry.transfer ||= Mcp::CleanupTransfer.new(receiver, @mutex) do
            payload = {transport: entry.transport, generation: entry.generation,
                       server_origin: origin, session_id: entry.session_id,
                       primary_error: entry.primary_error, cleanup_error: entry.cleanup_error, http_status: entry.http_status}.freeze
            @entries.delete(entry.generation)
            @changed.broadcast
            payload
          end
        end
        raise Phronomy::ToolError, "A different receiver owns this offer" unless transfer.receiver?(receiver)
        transfer
      end

      def begin_draining
        @mutex.synchronize { @draining = true }
      end

      # Independent, nonblocking evidence for administrative reconciliation.
      # @api private
      def shutdown_cleanup_ready?
        @mutex.synchronize { @draining && @entries.empty? }
      end

      def wait_until_idle(deadline)
        @mutex.synchronize do
          until @entries.empty?
            # Open transports still belong to their caller. Failed closes need
            # a recipient. Neither condition can be resolved by a pool drain.
            return false if @entries.any? { |_, entry| [:open, :reserved, :failed].include?(entry.state) }
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            return false unless remaining.positive?
            @changed.wait(@mutex, remaining)
          end
          true
        end
      end

      private

      def ensure_accepting!
        raise Phronomy::RuntimeShutdownError, "MCP transport admission has closed" if @draining
      end

      def run_close(entry)
        Thread.handle_interrupt(Object => :never) do
          claimed = @mutex.synchronize do
            next false unless entry.state == :queued
            entry.state = :closing
            true
          end
          return false unless claimed
          completed = false
          begin
            Thread.handle_interrupt(Object => :immediate) { close_transport(entry) }
            completed = true
          rescue Exception => error # rubocop:disable Lint/RescueException
            failure = error
            raise unless error.is_a?(StandardError)
          ensure
            if completed
              forget(entry)
            else
              # A throw or thread exit can unwind the SDK without an exception
              # object. Only the returned close proves its release condition.
              @mutex.synchronize do
                entry.cleanup_error = failure || Phronomy::ToolError.new("MCP transport close ended without confirmation")
                entry.state = :failed
                @changed.broadcast
              end
            end
          end
        end
        true
      end

      def close_transport(entry)
        # The HTTP SDK can clear its local session ID even when DELETE fails.
        # Keep it solely for the explicitly accepting management recipient.
        if entry.transport.respond_to?(:session_id)
          entry.session_id = entry.transport.session_id&.dup&.freeze
        end
        entry.transport.close
        if entry.session_id && ![200, 204, 404].include?(entry.http_status)
          status = entry.http_status ? "HTTP #{entry.http_status}" : "no matching DELETE response"
          raise Phronomy::ToolError.new("MCP session termination is unconfirmed (#{status})",
            code: "mcp.session_termination_unconfirmed")
        end
      end

      def forget(entry)
        @mutex.synchronize do
          entry.state = :released
          @entries.delete(entry.generation)
          @changed.broadcast
        end
      end
    end
  end
end
