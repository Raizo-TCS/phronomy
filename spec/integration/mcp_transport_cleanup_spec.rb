# frozen_string_literal: true

require_relative "spec_helper"
require "webrick"
require "mcp"

RSpec.describe "MCP HTTP session cleanup", :integration do
  let(:events) { Queue.new }
  let(:generations) { Queue.new.tap { |ids| ids << "discovery" << "live" } }

  around do |example|
    history = events
    sessions = generations
    final_status = live_status
    servlet = Class.new(WEBrick::HTTPServlet::AbstractServlet) do
      define_method(:service) do |request, response|
        response["content-type"] = "application/json"
        if request.request_method == "DELETE"
          session = request["mcp-session-id"]
          history << ["DELETE", session]
          response.status = (session == "live") ? final_status : 204
          response.body = "{}"
        else
          rpc = JSON.parse(request.body)
          method = rpc.fetch("method")
          history << [method, request["mcp-session-id"]]
          result = case method
          when "initialize"
            response["mcp-session-id"] = sessions.pop(true)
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
    @server_origin = "http://127.0.0.1:#{server.config.fetch(:Port)}"
    example.run
  ensure
    server&.shutdown
    thread&.join(2)
  end

  let(:tool) { Phronomy::Tools::Mcp.from_server("#{@server_origin}/mcp", tool_name: "search") }

  def expect_one_business_call_and_two_deletes
    requests = Array.new(events.size) { events.pop(true) }
    expect(requests.select { |event| event.first == "DELETE" }).to eq([["DELETE", "discovery"], ["DELETE", "live"]])
    expect(requests.count { |method, _| method == "tools/call" }).to eq(1)
  end

  [200, 204, 404].each do |status|
    context "with DELETE HTTP #{status}" do
      let(:live_status) { status }

      it "releases the generation after the exact session is terminated or already absent" do
        expect(tool.execute).to eq("recorded")
        tool.close
        expect(tool.cleanup_handle.pending).to be_empty
        expect_one_business_call_and_two_deletes
      end
    end
  end

  [202, 405, 503].each do |status|
    context "with DELETE HTTP #{status}" do
      let(:live_status) { status }

      it "keeps an unconfirmed remote session and never replays its business call or DELETE" do
        expect(tool.execute).to eq("recorded")
        2.times do
          expect { tool.close }.to raise_error(Phronomy::Tools::Mcp::CleanupError) do |error|
            expect(error.cleanup_handle).to equal(tool.cleanup_handle)
            row = error.pending.fetch(0)
            expect(row).to include(state: :failed, http_status: status)
            if status == 503
              expect(row.fetch(:cleanup_error)).to be_a(Faraday::ServerError)
            else
              expect(row.fetch(:cleanup_error).code).to eq("mcp.session_termination_unconfirmed")
            end
          end
        end
        state = tool.cleanup_handle.pending.fetch(0)
        expect(state).not_to have_key(:session_id)
        receiver = Object.new
        receipt = tool.cleanup_handle.offer_failed(state.fetch(:generation), receiver: receiver).accept!(receiver: receiver)
        expect(receipt).to include(session_id: "live", server_origin: @server_origin, http_status: status)
        expect(receipt.fetch(:transport).session_id).to be_nil
        expect_one_business_call_and_two_deletes
      end
    end
  end
end
