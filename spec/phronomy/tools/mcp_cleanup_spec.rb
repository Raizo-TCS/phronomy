# frozen_string_literal: true

require "spec_helper"

RSpec.describe Phronomy::Tools::Mcp, "transport ownership" do
  let(:discovery_transport) { instance_double(MCP::Client::Stdio, close: nil) }
  let(:transport) { instance_double(MCP::Client::Stdio, close: nil) }
  let(:definition) do
    instance_double(MCP::Client::Tool, name: "search", description: "Search",
      input_schema: {"type" => "object"}, output_schema: nil)
  end
  let(:discovery) { instance_double(MCP::Client, connect: nil, tools: [definition]) }
  let(:client) { instance_double(MCP::Client, connect: nil) }
  let(:close_error) { IOError.new("close failed") }
  let(:primary) { IOError.new("connection failed") }

  before do
    allow(MCP::Client::Stdio).to receive(:new).and_return(discovery_transport, transport)
    allow(MCP::Client).to receive(:new).and_return(discovery, client)
  end

  def build_tool
    described_class.from_server("stdio://review-server", tool_name: "search")
  end

  it "retains discovery cleanup with no returned Tool, including successful discovery" do
    allow(discovery_transport).to receive(:close).and_raise(close_error)
    expect { build_tool }.to raise_error(described_class::CleanupError) do |error|
      expect(error.primary_error).to be_nil
      expect(error.cause).to equal(close_error)
      expect(error.pending).to contain_exactly(include(purpose: :discovery, state: :failed,
        transport_id: discovery_transport.object_id, primary_error: nil, cleanup_error: close_error))
      expect(described_class.cleanup_handles).to eq([error.cleanup_handle])
      expect { error.cleanup_handle.close }.to raise_error(described_class::CleanupError)
    end
    expect(MCP::Client::Stdio).to have_received(:new).once
    expect(discovery_transport).to have_received(:close).once
  end

  it "preserves a failed discovery lookup alongside its SDK close error" do
    allow(discovery).to receive(:tools).and_raise(primary)
    allow(discovery_transport).to receive(:close).and_raise(close_error)
    expect { build_tool }.to raise_error(described_class::CleanupError) do |error|
      expect(error.primary_error).to equal(primary)
      expect(error.cause).to equal(primary)
      expect(error.pending.first.fetch(:primary_error)).to equal(primary)
      expect(error.pending.first.fetch(:cleanup_error)).to equal(close_error)
    end
  end

  [:client_construction, :connect].each do |phase|
    it "retains the exact connection transport when #{phase} and close fail" do
      if phase == :client_construction
        allow(MCP::Client).to receive(:new).with(transport: transport).and_raise(primary)
      else
        allow(client).to receive(:connect).and_raise(primary)
      end
      allow(transport).to receive(:close).and_raise(close_error)
      expect { build_tool }.to raise_error(described_class::CleanupError) do |error|
        expect(error.primary_error).to equal(primary)
        expect(error.pending).to contain_exactly(include(purpose: :connection, state: :failed,
          transport_id: transport.object_id, primary_error: primary, cleanup_error: close_error))
      end
      expect(discovery_transport).to have_received(:close).once
      expect(transport).to have_received(:close).once
    end
  end

  it "releases a reservation when construction never returns a transport" do
    allow(MCP::Client::Stdio).to receive(:new).and_raise(primary)
    expect { build_tool }.to raise_error(Phronomy::ToolError) { |error| expect(error.cause).to equal(primary) }
    expect(described_class.cleanup_handles).to be_empty
  end

  it "propagates an interrupted SDK constructor and returns its unused reservation" do
    failure = Interrupt.new("SDK construction interrupted")
    allow(MCP::Client::Stdio).to receive(:new).and_raise(failure)
    expect { build_tool }.to raise_error(Interrupt) { |error| expect(error).to equal(failure) }
    expect(described_class.cleanup_handles).to be_empty
  end

  it "owns and closes the returned SDK handle when interrupted during its allocation" do
    entered, release = Queue.new, Queue.new
    handle = discovery_transport
    allow(MCP::Client::Stdio).to receive(:new) do
      entered << true
      release.pop
      handle
    end
    failure = Interrupt.new("caller interrupted")
    caller = Thread.new do
      build_tool
    rescue Interrupt => error
      error
    end
    Timeout.timeout(3) { entered.pop }
    caller.raise(failure)
    release << true
    expect(Timeout.timeout(3) { caller.value }).to equal(failure)
    expect(handle).to have_received(:close).once
    expect(described_class.cleanup_handles).to be_empty
  ensure
    release << true
  end

  %i[discovery connection].each do |purpose|
    it "preserves an interrupted #{purpose} handshake and its failed close" do
      target, resource = (purpose == :discovery) ? [discovery, discovery_transport] : [client, transport]
      failure = Interrupt.new("handshake interrupted")
      allow(target).to receive(:connect).and_raise(failure)
      allow(resource).to receive(:close).and_raise(close_error)
      expect { build_tool }.to raise_error(Interrupt) { |error| expect(error).to equal(failure) }
      handle = described_class.cleanup_handles.fetch(0)
      entry = handle.pending.fetch(0)
      expect(entry).to include(purpose: purpose, state: :failed, primary_error: failure, cleanup_error: close_error)
      receiver = Object.new
      receipt = handle.offer_failed(entry.fetch(:generation), receiver: receiver).accept!(receiver: receiver)
      expect(receipt.fetch(:transport)).to equal(resource)
      expect(resource).to have_received(:close).once
    end
  end

  it "allows transfer after an interrupted physical close has unwound" do
    tool = build_tool
    entered, release = Queue.new, Queue.new
    failure = Interrupt.new("physical close interrupted")
    allow(transport).to receive(:close) do
      entered << true
      release.pop
    end
    caller = Thread.new do
      tool.close
    rescue Interrupt => error
      error
    end
    Timeout.timeout(3) { entered.pop }
    entry = tool.cleanup_handle.pending.fetch(0)
    expect(entry.fetch(:state)).to eq(:closing)
    caller.raise(failure)
    expect(Timeout.timeout(3) { caller.value }).to equal(failure)
    handle = tool.cleanup_handle
    expect(handle.pending.fetch(0)).to include(state: :failed, cleanup_error: failure)
    expect(handle.finish_queued(entry.fetch(:generation))).to be(false)
    receiver = Object.new
    receipt = handle.offer_failed(entry.fetch(:generation), receiver: receiver).accept!(receiver: receiver)
    expect(receipt.fetch(:transport)).to equal(transport)
    expect(transport).to have_received(:close).once
  ensure
    release << true
  end

  it "records an unconfirmed release when the SDK leaves close without returning or raising" do
    tool = build_tool
    allow(transport).to receive(:close) { throw :left_sdk, :interrupted }
    expect(catch(:left_sdk) { tool.close }).to eq(:interrupted)
    entry = tool.cleanup_handle.pending.fetch(0)
    expect(entry).to include(state: :failed, transport_id: transport.object_id)
    expect(entry.fetch(:cleanup_error).message).to include("without confirmation")
    expect(transport).to have_received(:close).once
  end

  it "retains a known HTTP session when the SDK returns without observable DELETE evidence" do
    http = instance_double(MCP::Client::HTTP, close: nil, session_id: "opaque-session")
    allow(MCP::Client::HTTP).to receive(:new).and_return(http)
    expect {
      described_class.from_server("https://user:password@example.test/private?token=secret", tool_name: "search")
    }.to raise_error(described_class::CleanupError) do |error|
      expect(error.pending).to contain_exactly(include(server_origin: "https://example.test", state: :failed, http_status: nil))
      cause = error.pending.first.fetch(:cleanup_error)
      expect(cause.code).to eq("mcp.session_termination_unconfirmed")
      expect(cause.message).to include("no matching DELETE response")
    end
    expect(http).to have_received(:close).once
  end

  it "reserves bounded capacity before SDK construction and never evicts a failed transport" do
    stub_const("Phronomy::Tools::McpTransportRegistry::CAPACITY", 1)
    allow(discovery_transport).to receive(:close).and_raise(close_error)
    expect { build_tool }.to raise_error(described_class::CleanupError)
    expect { build_tool }.to raise_error(Phronomy::BackpressureError)
    expect(MCP::Client::Stdio).to have_received(:new).once
    expect(described_class.cleanup_handles.first.pending.first.fetch(:transport_id)).to eq(discovery_transport.object_id)
  end

  it "retains failed session recovery and transfers the exact resource only to the accepting receiver" do
    expired = MCP::Client::SessionExpiredError.new("expired", nil)
    allow(client).to receive(:call_tool).and_raise(expired)
    tool = build_tool
    allow(client).to receive(:connect).and_raise(primary)
    allow(transport).to receive(:close).and_raise(close_error)
    expect { tool.execute }.to raise_error(described_class::CleanupError) do |error|
      expect(error.primary_error).to equal(primary)
      expect(error.primary_error.cause).to equal(expired)
    end
    handle = tool.cleanup_handle
    generation = handle.pending.first.fetch(:generation)
    receiver = Object.new
    transfer = handle.offer_failed(generation, receiver: receiver)
    expect { transfer.accept!(receiver: Object.new) }.to raise_error(Phronomy::ToolError)
    expect { handle.offer_failed(generation, receiver: Object.new) }.to raise_error(Phronomy::ToolError)
    runtime = Phronomy::Runtime.instance
    registry = runtime.__shutdown_participant(key: Phronomy::Tools::McpTransportRegistry)
    expect(registry.shutdown_cleanup_ready?).to be(false)
    expect(runtime.shutdown(timeout: 0).cleanup_complete?).to be(false)
    expect(registry.shutdown_cleanup_ready?).to be(false)
    expect { tool.close }.to raise_error(described_class::CleanupError)
    start = Queue.new
    accepting = Array.new(4) do
      Thread.new do
        start.pop
        transfer.accept!(receiver: receiver)
      end
    end
    accepting.size.times { start << true }
    receipts = accepting.map do |thread|
      raise "transfer acceptance blocked" unless thread.join(2)
      thread.value
    end
    receipt = receipts.first
    expect(receipts).to all(equal(receipt))
    expect(receipt.fetch(:transport)).to equal(transport)
    expect(receipt.fetch(:primary_error)).to equal(primary)
    expect(receipt.fetch(:cleanup_error)).to equal(close_error)
    expect(transfer.accept!(receiver: receiver)).to equal(receipt)
    expect(registry.shutdown_cleanup_ready?).to be(true)
    expect(handle.pending).to be_empty
    tool.close
    expect(client).to have_received(:call_tool).once
    expect(transport).to have_received(:close).once
  end

  it "keeps an older failed close when a caller explicitly performs new business on a replacement" do
    first = build_tool
    allow(transport).to receive(:close).and_raise(close_error)
    expect { first.close }.to raise_error(described_class::CleanupError)
    fresh = instance_double(MCP::Client::Stdio, close: nil)
    replacement = instance_double(MCP::Client, connect: nil,
      call_tool: {"result" => {"content" => [{"type" => "text", "text" => "new"}]}})
    allow(MCP::Client::Stdio).to receive(:new).and_return(fresh)
    allow(MCP::Client).to receive(:new).and_return(replacement)
    expect(first.execute).to eq("new")
    expect(first.cleanup_handle.pending.map { |item| item[:state] }).to eq([:failed, :open])
    expect { first.close }.to raise_error(described_class::CleanupError) do |error|
      expect(error.pending).to contain_exactly(include(state: :failed, transport_id: transport.object_id))
    end
    expect(transport).to have_received(:close).once
    expect(fresh).to have_received(:close).once
    expect(replacement).to have_received(:call_tool).once
  end

  it "can finish a queued first close after shutdown without duplicating delayed delivery" do
    runtime = Phronomy::Runtime.instance
    cancelled = MCP::CancelledError.new(reason: "remote")
    allow(client).to receive(:call_tool).and_raise(cancelled)
    delayed = nil
    pool = instance_double(Phronomy::Concurrency::OffloadPool)
    allow(runtime).to receive(:pool).with(:mcp_cleanup, size: 2, queue_size: 100).and_return(pool)
    allow(pool).to receive(:submit).with(on_full: :raise) { |&work| delayed = work }
    tool = build_tool
    expect { tool.execute }.to raise_error(Phronomy::CancellationError)
    report = runtime.shutdown(timeout: 0)
    expect(report.cleanup_complete?).to be(false)
    handle = described_class.cleanup_handles(runtime: runtime).fetch(0)
    generation = handle.pending.fetch(0).fetch(:generation)
    expect { tool.execute }.to raise_error(Phronomy::RuntimeShutdownError)
    expect(handle.finish_queued(generation)).to be(true)
    delayed.call
    expect(handle.finish_queued(generation)).to be(false)
    expect(handle.pending).to be_empty
    expect(runtime.shutdown).to equal(report)
    expect(transport).to have_received(:close).once
    expect(client).to have_received(:call_tool).once
  end

  it "submits a detached close to the acquisition Runtime even when the default has changed" do
    origin = Phronomy::Runtime.instance
    tool = build_tool
    replacement = Phronomy::Runtime.new
    Phronomy::Runtime.replace_default_for_test(replacement)
    allow(client).to receive(:call_tool).and_raise(MCP::CancelledError.new(reason: "remote"))
    pool = instance_double(Phronomy::Concurrency::OffloadPool)
    expect(origin).to receive(:pool).with(:mcp_cleanup, size: 2, queue_size: 100).and_return(pool)
    expect(replacement).not_to receive(:pool)
    expect(pool).to receive(:submit).with(on_full: :raise).and_yield
    expect { tool.execute }.to raise_error(Phronomy::CancellationError)
    expect(tool.cleanup_handle.pending).to be_empty
    expect(described_class.cleanup_handles(runtime: replacement)).to be_empty
  ensure
    Phronomy::Runtime.restore_default_for_test(origin)
  end

  it "closes open transports through the original Runtime's scope after shutdown and default replacement" do
    runtime = Phronomy::Runtime.instance
    tool = build_tool
    original = runtime.shutdown(timeout: 0)
    expect(original.cleanup_complete?).to be(false)
    fresh = Phronomy::Runtime.new
    Phronomy::Runtime.replace_default_for_test(fresh)
    expect(described_class.cleanup_handles).to be_empty
    handle = described_class.cleanup_handles(runtime: runtime).fetch(0)
    expect(handle).to equal(tool.cleanup_handle)
    handle.close
    expect(handle.pending).to be_empty
    expect(runtime.shutdown).to equal(original)
    expect(transport).to have_received(:close).once
  ensure
    Phronomy::Runtime.restore_default_for_test(runtime)
  end
end
