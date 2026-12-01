# frozen_string_literal: true

require "securerandom"
require "time"

module Phronomy
  module Agent
    # Application-facing notification for one suspended ToolCall batch.
    #
    # The request contains display-safe values only. Internal policy input is
    # represented by {ApprovalEvaluationRequest} and is deliberately separate.
    #
    # @api public
    class ToolApprovalRequest
      # One ToolInvocation included in a batch approval request.
      # @api public
      class Item
        attr_reader :tool_invocation_id,
          :tool_call_id,
          :tool_name,
          :arguments,
          :facts,
          :reason,
          :origin,
          :metadata

        def initialize(
          tool_invocation_id:,
          tool_call_id:,
          tool_name:,
          arguments:,
          facts:,
          reason:,
          origin:,
          metadata:
        )
          @tool_invocation_id = tool_invocation_id.to_s.freeze
          @tool_call_id = tool_call_id&.to_s&.freeze
          @tool_name = tool_name.to_s.freeze
          @arguments = immutable_copy(arguments)
          @facts = immutable_copy(facts)
          @reason = reason&.to_s&.freeze
          @origin = origin.to_sym
          @metadata = immutable_copy(metadata)
          freeze
        end

        def self.from_h(hash)
          values = hash.to_h { |key, value| [key.to_s, value] }
          new(
            tool_invocation_id: values.fetch("tool_invocation_id"),
            tool_call_id: values["tool_call_id"],
            tool_name: values.fetch("tool_name"),
            arguments: values.fetch("arguments", {}),
            facts: values.fetch("facts", {}),
            reason: values["reason"],
            origin: values.fetch("origin", "local"),
            metadata: values.fetch("metadata", {})
          )
        end

        def to_h
          {
            tool_invocation_id: @tool_invocation_id,
            tool_call_id: @tool_call_id,
            tool_name: @tool_name,
            arguments: @arguments,
            facts: @facts,
            reason: @reason,
            origin: @origin,
            metadata: @metadata
          }
        end

        private

        def immutable_copy(value)
          Phronomy::Values::Immutable.copy(value)
        end
      end

      attr_reader :id, :execution_id, :items, :created_at

      def self.from_h(hash)
        source = hash.to_h { |key, value| [key.to_s, value] }
        items = Array(source.fetch("items")).map { |item| Item.from_h(item) }
        new(
          execution_id: source.fetch("execution_id"),
          items: items,
          id: source.fetch("id"),
          created_at: Time.iso8601(source.fetch("created_at"))
        )
      end

      def self.build(agent_invocation)
        pending = agent_invocation.tool_invocations.select(&:awaiting_approval?)
        new(
          execution_id: agent_invocation.execution_id,
          items: pending.map { |invocation| build_item(invocation) }
        )
      end

      def self.build_item(invocation)
        display = invocation.approval_display
        item = Item.new(
          tool_invocation_id: invocation.id,
          tool_call_id: invocation.tool_call_id,
          tool_name: invocation.tool_name,
          arguments: display.fetch(:arguments),
          facts: display.fetch(:facts),
          reason: invocation.authorization_reason,
          origin: invocation.origin,
          metadata: invocation.metadata
        )
        if Phronomy::Values::Serializable.known_duplicate_keys?([item.arguments, item.facts, item.metadata])
          raise duplicate_display_error
        end
        item
      end
      private_class_method :build_item

      # @api private
      def self.duplicate_display_error
        Phronomy::ConfigurationError.new("Approval display has duplicate JSON object names",
          code: "agent.approval_display_duplicate_key")
      end

      def initialize(execution_id:, items:, id: SecureRandom.uuid, created_at: Time.now.utc)
        raise ArgumentError, "ToolApprovalRequest requires at least one item" if items.empty?
        if execution_id.nil? || execution_id.to_s.empty?
          raise ArgumentError, "ToolApprovalRequest requires execution_id"
        end

        @id = id.to_s.freeze
        @execution_id = execution_id.to_s.freeze
        @items = items.dup.freeze
        @created_at = created_at
        freeze
      end

      def to_h
        request_fields
      end

      # Project the framework-owned subject for durable approval and its journal.
      # Exact requests built by the Agent bypass public notification export.
      # Extension subclasses retain their existing serialization behavior.
      # @api private
      def persistence_payload
        instance_of?(ToolApprovalRequest) ? request_fields : to_h
      end

      private

      def request_fields
        {
          id: @id,
          execution_id: @execution_id,
          items: @items.map(&:to_h),
          created_at: @created_at.iso8601
        }
      end
    end
  end
end
