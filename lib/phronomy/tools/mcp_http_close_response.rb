# frozen_string_literal: true

require "faraday"

module Phronomy
  module Tools
    # The SDK's Faraday customization block installs this observer on the exact
    # connection that sends the session DELETE. Keep only its numerical status.
    # @api private
    class McpHttpCloseResponse < Faraday::Middleware
      def initialize(app, entry)
        super(app)
        @entry = entry
      end

      def on_complete(env)
        return unless env.method == :delete && @entry.session_id
        return unless env.request_headers["Mcp-Session-Id"] == @entry.session_id
        @entry.http_status = env.status
      end
    end
  end
end
