# frozen_string_literal: true

require_relative "spec_helper"
require "webrick"
require "mcp"

RSpec.describe "MCP HTTP session cleanup", :integration do
  it "retains an unsuccessful session DELETE without sending another DELETE or tools/call" do
    # The acceptance profile includes the SDK's session-bearing HTTP transport.
    # Earlier 1.x SDKs may implement HTTP close as a local-only operation.
    skip "session DELETE profile is pinned to MCP 1.11.0" unless MCP::VERSION == "1.11.0"

    events = Queue.new
    generations = Queue.new
    generations << "discovery" << "live"
    servlet = Class.new(WEBrick::HTTPServlet::AbstractServlet) do
      define_method(:service) do |request, response|
        response["content-type"] = "application/json"
        if request.request_method == "DELETE"
          session = request["mcp-session-id"]
          events << ["DELETE", session]
          response.status = (session == "live") ? 503 : 200
          response.body = "{}"
        else
          rpc = JSON.parse(request.body)
          method = rpc.fetch("method")
          events << [method, request["mcp-session-id"]]
          result = case method
          when "initialize"
            response["mcp-session-id"] = generations.pop(true)
            {"protocolVersion" => "2025-03-26", "capabilities" => {"tools" => {}},
             "serverInfo" => {"name" => "close-test", "version" => "1"}}
          when "tools/list"
            {"tools" => [{"name" => "search", "inputSchema" => {"type" => "object"}}]}
          when "tools/call"
            {"content" => [{"type" => "text", "text" => "recorded"}]}
          when "notifications/initialized"
            response.status = 202
          end
          response.body = result ? JSON.generate({"jsonrpc" => "2.0", "id" => rpc["id"], "result" => result}) : ""
        end
      end
    end
    server = WEBrick::HTTPServer.new(BindAddress: "127.0.0.1", Port: 0,
      Logger: WEBrick::Log.new(IO::NULL), AccessLog: [])
    server.mount("/mcp", servlet)
    thread = Thread.new { server.start }
    tool = Phronomy::Tools::Mcp.from_server("http://127.0.0.1:#{server.config.fetch(:Port)}/mcp", tool_name: "search")
    expect(tool.execute).to eq("recorded")
    2.times do
      expect { tool.close }.to raise_error(Phronomy::Tools::Mcp::CleanupError) do |error|
        expect(error.cleanup_handle).to equal(tool.cleanup_handle)
        expect(error.pending).to contain_exactly(include(state: :failed, cleanup_error: a_kind_of(Faraday::ServerError)))
      end
    end
    state = tool.cleanup_handle.pending.fetch(0)
    expect(state).not_to have_key(:session_id)
    receiver = Object.new
    receipt = tool.cleanup_handle.offer_failed(state.fetch(:generation), receiver: receiver).accept!(receiver: receiver)
    expect(receipt.fetch(:session_id)).to eq("live")
    expect(receipt.fetch(:transport).session_id).to be_nil
    expect(receipt.fetch(:server_origin)).to eq("http://127.0.0.1:#{server.config.fetch(:Port)}")
    requests = Array.new(events.size) { events.pop(true) }
    expect(requests.select { |event| event.first == "DELETE" }).to eq([["DELETE", "discovery"], ["DELETE", "live"]])
    expect(requests.count { |method, _| method == "tools/call" }).to eq(1)
  ensure
    server&.shutdown
    thread&.join(2)
  end
end
