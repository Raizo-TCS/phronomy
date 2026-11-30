# frozen_string_literal: true

require "json"
require "mcp"
require "shellwords"
require "uri"

module Phronomy
  module Tools
    # A Phronomy::Tool::Base subclass that wraps a tool exposed by an external
    # MCP (Model Context Protocol) server.
    #
    # Uses the official MCP Ruby SDK v1.x for transport handling, which provides
    # the MCP initialize handshake, HTTP/SSE parsing, and request cancellation.
    #
    # Supports two transport schemes:
    # - <b>"stdio://\<command\>"</b> — spawns a child process via MCP::Client::Stdio.
    # - <b>"http://\<url\>"</b> / <b>"https://\<url\>"</b> — connects via MCP::Client::HTTP.
    #
    # Each generated tool instance owns one MCP client. Calls, reconnects, and
    # explicit close operations are serialized because the SDK's stdio transport
    # does not support concurrent response readers.
    #
    # @example
    #   web_search = Phronomy::Tools::Mcp.from_server(
    #     "stdio://./mcp-server",
    #     tool_name: "search_web"
    #   )
    #   agent_class.tools(web_search)
    class Mcp < Phronomy::Tool::Base
      SUPPORTED_SCHEMA_DIALECTS = [
        "https://json-schema.org/draft/2020-12/schema",
        "https://json-schema.org/draft/2020-12/schema#"
      ].freeze
      SUPPORTED_ROOT_KEYS = %w[$schema type properties required title description additionalProperties].freeze
      SUPPORTED_PROPERTY_KEYS = %w[type description enum title].freeze
      IGNORED_PROPERTY_KEYS = %w[
        minimum maximum exclusiveMinimum exclusiveMaximum multipleOf
        minLength maxLength pattern format default examples
      ].freeze
      SUPPORTED_TYPES = %w[string integer number boolean].freeze

      private_constant :SUPPORTED_SCHEMA_DIALECTS,
        :SUPPORTED_ROOT_KEYS,
        :SUPPORTED_PROPERTY_KEYS,
        :IGNORED_PROPERTY_KEYS,
        :SUPPORTED_TYPES

      # A process-local view of the transports owned by one Tool or factory.
      class CleanupHandle
        # @api public
        attr_reader :server_origin

        # @api private
        def initialize(registry, registry_mutex, server_origin:)
          @server_origin = server_origin.dup.freeze
          @registry = registry
          @registry_mutex = registry_mutex
        end

        # Close through the original Tool's serialized call boundary, even if
        # the host only retained the Runtime. A factory can also own failures.
        # @api public
        def close
          tool = @registry_mutex.synchronize { @tool }
          return tool.close if tool
          Mcp.send(:raise_incomplete!, self)
        end

        # @api private
        def attach(tool)
          @registry_mutex.synchronize do
            raise Phronomy::ToolError, "MCP cleanup scope already has a Tool" if @tool
            @tool = tool
          end
        end

        # @api public
        def pending = @registry.pending(self)

        # Performs a queued first close on the calling thread. A running or
        # completed attempt is never repeated.
        # @api public
        def finish_queued(generation) = @registry.finish_queued(self, generation)

        # Prepare a transfer of failed cleanup to one process-local recipient.
        # @api public
        def offer_failed(generation, receiver:) = @registry.offer(self, generation, receiver)

        # @api private
        def check_admission! = @registry.check_admission!

        # @api private
        def acquire(purpose, &build) = @registry.acquire(self, purpose, &build)

        # @api private
        def close_entry(entry, primary_error:, async: false)
          @registry.close(entry, primary_error: primary_error, async: async)
        end
      end

      # Only the designated management recipient can accept. The receipt keeps
      # the original SDK object and both errors available after acceptance.
      class CleanupTransfer
        # @api private
        def initialize(receiver, registry_mutex, &accept)
          @receiver = receiver
          @accept = accept
          @registry_mutex = registry_mutex
        end

        # @api private
        def receiver?(receiver) = @receiver.equal?(receiver)

        # @api public
        def accept!(receiver:)
          raise Phronomy::ToolError, "Incorrect MCP transfer receiver" unless receiver?(receiver)
          @registry_mutex.synchronize do
            # Removing the obligation and publishing its receipt form one change.
            Thread.handle_interrupt(Object => :never) do
              @receipt ||= @accept.call
              @accept = nil
              @receipt
            end
          end
        end
      end

      class CleanupError < Phronomy::ToolError
        attr_reader :cleanup_handle, :pending, :primary_error

        # @api private
        def initialize(cleanup_handle, pending, primary_error)
          @cleanup_handle = cleanup_handle
          @pending = pending
          @primary_error = primary_error
          super("MCP transport cleanup is incomplete (#{pending.size} retained)", code: "mcp.cleanup_incomplete")
        end
      end

      class << self
        # Build a Mcp instance by querying a running MCP server for the
        # tool definition identified by +tool_name+.
        #
        # +additionalProperties+ omitted from the remote schema is accepted, but
        # Phronomy still exposes and accepts only parameters declared in +properties+.
        #
        # @param server_uri [String] URI of the MCP server.
        # @param tool_name [String] the tool name as registered in the MCP server
        # @param headers [Hash] additional HTTP headers forwarded to discovery and execution
        # @return [Mcp] configured tool instance
        # @api public
        def from_server(server_uri, tool_name:, headers: {})
          scope = cleanup_scope(server_uri)
          tool_def = Thread.handle_interrupt(Object => :never) do
            entry = scope.acquire(:discovery) do |reservation|
              acquire_transport(server_uri, headers: headers, reservation: reservation)
            end
            primary = nil
            begin
              Thread.handle_interrupt(Object => :immediate) do
                client = MCP::Client.new(transport: entry.transport)
                client.connect
                extract_tool_def(client, tool_name.to_s, server_uri)
              end
            rescue Exception => error # rubocop:disable Lint/RescueException
              primary = error
              raise if !error.is_a?(StandardError) || error.is_a?(ArgumentError) || error.is_a?(Phronomy::ToolError)
              raise Phronomy::ToolError, "MCP connection failed: #{error.message}"
            ensure
              scope.close_entry(entry, primary_error: primary)
              raise_incomplete!(scope, primary) if !primary || primary.is_a?(StandardError)
            end
          end

          build_tool_class(tool_name, server_uri, tool_def, headers: headers).new(cleanup_handle: scope)
        end

        # Lookup only. Supplying the originating Runtime also works after shutdown.
        # @api public
        def cleanup_handles(runtime: nil)
          McpTransportRegistry.lookup.call(runtime)&.handles || [].freeze
        end

        private

        def cleanup_scope(server_uri)
          McpTransportRegistry.provider.call.cleanup_handle(server_origin: origin_metadata(server_uri).fetch(:server_origin))
        end

        def origin_metadata(server_uri)
          scheme, rest = server_uri.to_s.split("://", 2)
          server_origin = case scheme
          when "http", "https"
            uri = URI.parse("#{scheme}://#{rest}")
            default_port = (scheme == "https") ? 443 : 80
            suffix = (uri.port == default_port) ? "" : ":#{uri.port}"
            "#{scheme}://#{uri.host}#{suffix}"
          when "stdio"
            command = Shellwords.split(rest.to_s).first
            "stdio://#{command}"
          else
            scheme.to_s
          end
          {transport: scheme&.to_sym, server_origin: server_origin}
        rescue URI::InvalidURIError
          {transport: :unknown, server_origin: "unknown"}
        end

        def acquire_transport(uri, headers:, reservation:)
          build_transport(uri, headers: headers, reservation: reservation)
        rescue ArgumentError, Phronomy::ToolError
          raise
        rescue => error
          raise Phronomy::ToolError, "MCP connection failed: #{error.message}"
        end

        def build_transport(uri, headers:, reservation:)
          scheme, path = uri.split("://", 2)
          case scheme
          when "stdio"
            argv = Shellwords.split(path.to_s)
            if argv.empty? || argv[0].to_s.empty?
              raise ArgumentError, "MCP stdio URI must include a command"
            end

            MCP::Client::Stdio.new(command: argv[0], args: argv[1..])
          when "http", "https"
            MCP::Client::HTTP.new(url: uri, headers: headers) do |connection|
              connection.use(McpHttpCloseResponse, reservation)
            end
          else
            raise ArgumentError,
              "Unsupported MCP transport scheme: #{scheme.inspect}. " \
              "Supported: 'stdio://', 'http://', 'https://'."
          end
        end

        def extract_tool_def(client, tool_name, server_uri)
          mcp_tool = client.tools.find { |tool| tool.name == tool_name }
          unless mcp_tool
            raise ArgumentError,
              "Tool #{tool_name.inspect} not found on MCP server #{server_uri.inspect}"
          end

          validate_supported_schema!(
            mcp_tool.input_schema,
            output_schema: mcp_tool.output_schema,
            tool_name: mcp_tool.name
          )

          input_schema = mcp_tool.input_schema
          properties = input_schema.fetch("properties", {})
          required_names = input_schema.fetch("required", [])

          {
            description: mcp_tool.description || tool_name,
            parameters: parse_schema_params(properties, required_names: required_names)
          }
        end

        def build_tool_class(tool_name, server_uri, tool_def, headers: {})
          klass = Class.new(Mcp)
          klass.tool_name(tool_name)
          klass.requires_approval true
          klass.instance_variable_set(:@mcp_server_uri, server_uri)
          klass.instance_variable_set(:@mcp_headers, headers.dup.freeze)

          klass.description(tool_def[:description] || tool_name)
          (tool_def[:parameters] || []).each do |parameter|
            options = {
              type: parameter.fetch(:type).to_sym,
              desc: parameter[:description].to_s,
              required: parameter.fetch(:required, false)
            }
            options[:enum] = parameter[:enum] if parameter.key?(:enum)
            klass.param(parameter.fetch(:name).to_sym, **options)
          end

          klass
        end

        def parse_schema_params(properties, required_names: [])
          properties.map do |name, schema|
            parameter = {
              name: name.to_s,
              type: schema.fetch("type"),
              description: schema["description"].to_s,
              required: required_names.include?(name.to_s)
            }
            parameter[:enum] = schema["enum"] if schema.key?("enum")
            parameter
          end
        end

        def validate_supported_schema!(input_schema, output_schema:, tool_name:)
          unless input_schema.is_a?(Hash) && input_schema["type"] == "object"
            raise Phronomy::ToolError,
              "MCP tool #{tool_name.inspect} must use an object input schema"
          end

          dialect = input_schema["$schema"]
          if dialect && !SUPPORTED_SCHEMA_DIALECTS.include?(dialect)
            raise Phronomy::ToolError,
              "MCP tool #{tool_name.inspect} uses unsupported JSON Schema dialect #{dialect.inspect}"
          end

          unknown_root = input_schema.keys - SUPPORTED_ROOT_KEYS
          if unknown_root.any?
            raise Phronomy::ToolError,
              "MCP tool #{tool_name.inspect} uses unsupported root schema keywords: " \
              "#{unknown_root.join(", ")}"
          end

          additional_properties = input_schema["additionalProperties"]
          unless additional_properties.nil? || additional_properties == false
            raise Phronomy::ToolError,
              "MCP tool #{tool_name.inspect} uses additionalProperties: " \
              "#{additional_properties.inspect} (only false or omission is supported)"
          end

          properties = input_schema["properties"] || {}
          unless properties.is_a?(Hash)
            raise Phronomy::ToolError,
              "MCP tool #{tool_name.inspect} has an invalid properties schema"
          end

          required_names = input_schema["required"] || []
          unless required_names.is_a?(Array) && required_names.all? { |name| name.is_a?(String) }
            raise Phronomy::ToolError,
              "MCP tool #{tool_name.inspect} has an invalid required list"
          end

          unknown_required = required_names - properties.keys
          if unknown_required.any?
            raise Phronomy::ToolError,
              "MCP tool #{tool_name.inspect} requires undefined parameters: " \
              "#{unknown_required.inspect}"
          end

          properties.each do |name, schema|
            validate_property_schema!(tool_name, name, schema)
          end

          if output_schema
            warn_mcp(
              "[Phronomy] MCP tool '#{tool_name}' has an output schema; " \
              "Phronomy does not yet use it for validation"
            )
          end
        end

        def validate_property_schema!(tool_name, name, schema)
          unless name.is_a?(String)
            raise Phronomy::ToolError,
              "MCP tool #{tool_name.inspect} has a non-string property key: #{name.inspect}"
          end
          unless schema.is_a?(Hash)
            raise Phronomy::ToolError,
              "MCP parameter #{name.inspect} must have an object schema"
          end

          type = schema["type"]
          unless type.is_a?(String) && SUPPORTED_TYPES.include?(type)
            raise Phronomy::ToolError,
              "MCP parameter #{name.inspect} uses unsupported type #{type.inspect}"
          end

          if schema.key?("enum")
            enum = schema["enum"]
            unless enum.is_a?(Array)
              raise Phronomy::ToolError,
                "MCP parameter #{name.inspect} has an invalid enum (must be an Array)"
            end
            validate_enum_values!(type, enum, tool_name: tool_name, parameter_name: name)
          end

          ignored = IGNORED_PROPERTY_KEYS.select { |key| schema.key?(key) }
          if ignored.any?
            warn_mcp(
              "[Phronomy] MCP tool '#{tool_name}' parameter '#{name}' has " \
              "constraint keywords #{ignored.inspect}; they will be ignored"
            )
          end

          unknown_property = schema.keys - SUPPORTED_PROPERTY_KEYS - IGNORED_PROPERTY_KEYS
          if unknown_property.any?
            raise Phronomy::ToolError,
              "MCP parameter #{name.inspect} uses unsupported schema keywords: " \
              "#{unknown_property.join(", ")}"
          end
        end

        def validate_enum_values!(type, values, tool_name:, parameter_name:)
          valid = values.all? do |value|
            case type
            when "string" then value.is_a?(String)
            when "integer" then value.is_a?(Integer)
            when "number" then value.is_a?(Numeric)
            when "boolean" then value == true || value == false
            end
          end
          return if valid

          raise Phronomy::ToolError,
            "MCP tool #{tool_name.inspect} parameter #{parameter_name.inspect} " \
            "has enum values incompatible with #{type}"
        end

        def warn_mcp(message)
          logger = Phronomy::RuntimeSettings.current.logger
          if logger
            logger.warn(message)
          else
            Kernel.warn(message)
          end
        end

        def raise_incomplete!(scope, primary = nil)
          pending = scope.pending
          return if pending.empty?
          raise CleanupError.new(scope, pending, primary), cause: primary || pending.first[:cleanup_error]
        end
      end

      # MCP Tools fail closed by default and identify their remote origin.
      def tool_origin
        :mcp
      end

      def approval_metadata
        self.class.send(:origin_metadata, self.class.instance_variable_get(:@mcp_server_uri))
      end

      # @api private
      def initialize(cleanup_handle: nil)
        @cleanup_handle = cleanup_handle || self.class.send(:cleanup_scope, self.class.instance_variable_get(:@mcp_server_uri))
        @mcp_call_mutex = Mutex.new
        @mcp_client = nil
        @mcp_call_mutex.synchronize do
          @cleanup_handle.attach(self)
          build_and_connect_client!
        end
      end

      # Executes the remote MCP tool.
      # @param cancellation_token [Phronomy::Concurrency::CancellationToken, nil]
      # @return [String, Array, Hash]
      # @api public
      def execute(cancellation_token: nil, **args)
        @mcp_call_mutex.synchronize do
          @cleanup_handle.check_admission!
          ensure_mcp_client!
          perform_mcp_call(cancellation_token: cancellation_token, args: args)
        end
      end

      # Management access to this Tool's current and detached generations.
      # @api public
      attr_reader :cleanup_handle

      # Closes the current connection synchronously. Reports any pending or
      # failed detached cleanup immediately. A later call may reconnect.
      # @raise [CleanupError] if this scope still owns transports
      # @api public
      def close
        @mcp_call_mutex.synchronize do
          detach_mcp_client!(primary_error: nil)
          self.class.send(:raise_incomplete!, @cleanup_handle)
        end
      end

      private

      def perform_mcp_call(cancellation_token:, args:)
        subscriptions = Phronomy::Concurrency::ResultSubscriptions.new
        mcp_cancellation = build_mcp_cancellation(cancellation_token, subscriptions: subscriptions)
        response = begin
          @mcp_client.call_tool(
            name: self.class.tool_name,
            arguments: args.transform_keys(&:to_s),
            cancellation: mcp_cancellation
          )
        rescue MCP::CancelledError => e
          detach_mcp_client!(primary_error: e, async: true)
          message = "MCP tool call was cancelled"
          message += ": #{e.reason}" if e.respond_to?(:reason) && e.reason
          raise Phronomy::CancellationError, message
        rescue MCP::Client::SessionExpiredError
          recover_expired_session!
        rescue MCP::Client::ServerError => e
          raise Phronomy::ToolError,
            "MCP server returned error (#{e.code}): #{e.message}"
        rescue MCP::Client::InputRequiredError => e
          raise Phronomy::ToolError,
            "MCP tool requires unsupported multi-round-trip input: #{e.message}"
        rescue MCP::Client::ValidationError => e
          raise Phronomy::ToolError,
            "MCP response validation failed: #{e.message}"
        rescue MCP::Client::RequestHandlerError => e
          raise Phronomy::ToolError,
            "MCP request handler failed: #{e.message}"
        rescue => e
          raise Phronomy::ToolError, "MCP call failed: #{e.message}"
        end

        result = validate_call_tool_response!(response)
        format_tool_result(result)
      ensure
        # A caller-facing timeout can settle before this SDK call returns.
        # Keep its bridge alive until this invocation actually leaves the SDK.
        subscriptions&.close
      end

      def build_mcp_cancellation(cancellation_token, subscriptions:)
        return nil unless cancellation_token

        mcp_cancellation = MCP::Cancellation.new
        subscriptions.explicit_cancellation(cancellation_token) do
          mcp_cancellation.cancel(reason: "phronomy_cancelled")
        end
        mcp_cancellation
      end

      def recover_expired_session!
        begin
          @mcp_client.connect
        rescue => reconnect_error
          detach_mcp_client!(primary_error: reconnect_error)
          self.class.send(:raise_incomplete!, @cleanup_handle, reconnect_error)
          raise Phronomy::ToolError,
            "MCP session expired and reconnection failed: #{reconnect_error.message}"
        end

        raise Phronomy::ToolError,
          "MCP session expired; the connection was restored, but the tool call was not replayed"
      end

      def validate_call_tool_response!(response)
        unless response.is_a?(Hash)
          raise Phronomy::ToolError, "MCP tool returned a non-object response"
        end

        result = response["result"]
        unless result.is_a?(Hash)
          raise Phronomy::ToolError, "MCP tool response is missing a valid result"
        end

        content = result["content"]
        unless content.is_a?(Array)
          raise Phronomy::ToolError, "MCP tool result is missing valid content"
        end
        unless content.all? { |item| item.is_a?(Hash) }
          raise Phronomy::ToolError,
            "MCP tool result contains an invalid content item"
        end
        if result.key?("isError") && result["isError"] != true && result["isError"] != false
          raise Phronomy::ToolError, "MCP tool result has an invalid isError value"
        end

        result
      end

      def format_tool_result(result)
        content = result.fetch("content")
        texts = content.filter_map do |item|
          item["text"] if item["type"] == "text" && item["text"].is_a?(String)
        end

        if result["isError"] == true
          message = texts.join("\n")
          message = JSON.generate(result["structuredContent"] || content) if message.empty?
          return "MCP tool execution error: #{message}"
        end

        return texts.first if texts.length == 1
        return texts if texts.any?

        result["structuredContent"] || content
      end

      def ensure_mcp_client!
        build_and_connect_client! unless @mcp_client
      end

      def build_and_connect_client!
        uri = self.class.instance_variable_get(:@mcp_server_uri)
        headers = self.class.instance_variable_get(:@mcp_headers) || {}
        Thread.handle_interrupt(Object => :never) do
          entry = @cleanup_handle.acquire(:connection) do |reservation|
            self.class.send(:acquire_transport, uri, headers: headers, reservation: reservation)
          end
          primary = nil
          begin
            client = Thread.handle_interrupt(Object => :immediate) do
              MCP::Client.new(transport: entry.transport).tap(&:connect)
            end
            @mcp_entry = entry
            @mcp_client = client
          rescue Exception => error # rubocop:disable Lint/RescueException
            primary = error
            raise unless error.is_a?(StandardError)
            raise Phronomy::ToolError, "MCP connection failed: #{error.message}"
          ensure
            unless @mcp_entry.equal?(entry)
              @cleanup_handle.close_entry(entry, primary_error: primary)
              self.class.send(:raise_incomplete!, @cleanup_handle, primary) if !primary || primary.is_a?(StandardError)
            end
          end
        end
      end

      def detach_mcp_client!(primary_error:, async: false)
        Thread.handle_interrupt(Object => :never) do
          entry = @mcp_entry
          @mcp_entry = @mcp_client = nil
          @cleanup_handle.close_entry(entry, primary_error: primary_error, async: async) if entry
        end
      end
    end
  end
end
