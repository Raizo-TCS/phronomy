# frozen_string_literal: true

require "spec_helper"

RSpec.describe Phronomy::Tool::Operation do
  let(:tool_class) do
    Class.new(Phronomy::Tool::Base) do
      tool_name "operation-contract"
      param :value, type: :string
      def execute(value:) = value
    end
  end
  let(:tool) { tool_class.new }
  let(:submitter) { double("submission connection") }

  it "requires an explicit submission block for internal dispatch" do
    expect(Phronomy::Execution).not_to receive(:submit)
    expect(tool).not_to receive(:call)
    expect {
      described_class::Dispatch.call(tool: tool, args: {}, cancellation_token: nil, config: {})
    }.to raise_error(ArgumentError, "a submission block is required")
  end

  it "propagates a refused submission once without switching to the default destination" do
    tool_class.execution_mode :offloaded
    rejection = Phronomy::BackpressureError.new("full")
    attempts = 0
    expect(Phronomy::Execution).not_to receive(:submit)
    expect(tool).not_to receive(:call)
    expect {
      described_class::Dispatch.call(tool: tool, args: {value: "work"}, cancellation_token: nil, config: {}) do
        attempts += 1
        raise rejection
      end
    }.to raise_error(Phronomy::BackpressureError) { |error| expect(error).to equal(rejection) }
    expect(attempts).to eq(1)
  end

  it "preserves the exact public keywords for an external submitter" do
    tool_class.execution_mode :offloaded
    token = Phronomy::Concurrency::CancellationToken.new
    calls = []
    external = Object.new
    external.define_singleton_method(:submit) do |cancellation_token:, on_full:, &work|
      calls << [cancellation_token, on_full]
      Phronomy::AsyncResult.completed(work.call)
    end
    expect(tool).to receive(:call).with({value: "ok"}, cancellation_token: token).and_call_original
    result = described_class.call_async(tool: tool, args: {value: "ok"},
      cancellation_token: token, submitter: external, on_full: :timeout)
    expect(result.wait_result).to eq("ok")
    expect(calls).to eq([[token, :timeout]])
  end

  {raise: :immediate, wait: :wait, timeout: :wait_up_to}.each do |policy, admission|
    it "translates #{policy} for the default submission destination" do
      tool_class.execution_mode :offloaded
      handle = Phronomy::AsyncResult.deferred
      expect(Phronomy::Execution).to receive(:submit).with(admission: admission, cancellation_token: nil).once do |&work|
        handle.complete(work.call)
        handle
      end
      result = described_class.call_async(tool: tool, args: {value: "ok"}, on_full: policy)
      expect(result).to equal(handle)
      expect(result.wait_result).to eq("ok")
    end
  end

  it "executes cooperative work inline without selecting a Runtime or submission mechanism" do
    tool_class.execution_mode :cooperative
    expect(submitter).not_to receive(:submit)
    expect(Phronomy::Runtime).not_to receive(:instance)
    result = described_class.call_async(tool: tool, args: {value: "inline"}, submitter: submitter)
    expect(result).to be_done
    expect(result.wait_result).to eq("inline")
  end

  it "submits default offloaded work through the supplied connection and preserves its handle" do
    tool_class.execution_mode :offloaded
    token = Phronomy::Concurrency::CancellationToken.new
    operation = Phronomy::AsyncResult.deferred
    work = nil
    expect(submitter).to receive(:submit).with(cancellation_token: token, on_full: :raise) { |&block|
      work = block
      operation
    }
    expect(Phronomy::Runtime).not_to receive(:instance)
    result = described_class.call_async(tool: tool, args: {value: "worker"}, cancellation_token: token, submitter: submitter)
    expect(result).to be(operation)
    expect(result).not_to be_done
    operation.complete(work.call)
    expect(result.wait_result).to eq("worker")
  end

  it "preserves custom async keywords, config identity and the original completion handle" do
    operation = Phronomy::AsyncResult.deferred
    received = nil
    tool.define_singleton_method(:call_async) do |args, cancellation_token: nil, config: {}|
      received = [args, cancellation_token, config]
      operation
    end
    config = {suffix: "custom"}.freeze
    expect(submitter).not_to receive(:submit)
    result = described_class.call_async(tool: tool, args: {value: "custom"}, config: config, submitter: submitter)
    expect(result).to be(operation)
    expect(received).to eq([{value: "custom"}, nil, config])
    expect(received.last).to be(config)
  end

  it "allows a custom call_async to delegate to the existing Base protocol with super" do
    tool_class.execution_mode :cooperative
    tool_class.class_eval do
      def call_async(args, cancellation_token: nil, config: {})
        super.map { |result| "custom:#{result}" }
      end
    end
    expect(described_class.call_async(tool: tool, args: {value: "ok"}).wait_result).to eq("custom:ok")
  end

  it "rejects an invalid custom completion handle" do
    tool.define_singleton_method(:call_async) { |*args, **kwargs| :not_a_handle }
    expect { described_class.call_async(tool: tool, args: {}) }.to raise_error(Phronomy::ToolError, /completion handle/)
  end

  it "rejects an invalid execution mode before invoking even a custom operation" do
    allow(tool_class).to receive(:execution_mode).and_return(:invalid)
    expect(tool).not_to receive(:call_async)
    expect { described_class.call_async(tool: tool, args: {}) }.to raise_error(Phronomy::ConfigurationError, /unknown Tool execution_mode/)
  end

  it "propagates admission rejection without retrying on a different connection" do
    tool_class.execution_mode :offloaded
    error = Phronomy::BackpressureError.new("full")
    expect(submitter).to receive(:submit).once.and_raise(error)
    expect(Phronomy::Execution).not_to receive(:submit)
    expect { described_class.call_async(tool: tool, args: {}, submitter: submitter) }.to raise_error { |raised| expect(raised).to be(error) }
  end

  it "maps a custom asynchronous result without losing physical completion after cancellation" do
    source = Phronomy::Concurrency::PhysicalCompletionTask.deferred
    tool_class.define_method(:call_async) { |*args, **kwargs| source }
    transformations = []
    derived = described_class.with_result_transform(tool_class) do |value, name, args|
      transformations << [value, name, args]
      "mapped:#{value}"
    end
    result = described_class.call_async(tool: derived.new, args: {value: "late"})
    source.cancel!(Phronomy::CancellationError.new("cancelled"))
    expect { result.wait_result }.to raise_error(Phronomy::CancellationError)
    expect(result.physical_complete?).to be(false)
    expect(transformations).to be_empty
    source.mark_physical_complete!
    expect(result.physical_complete?).to be(true)
  end

  it "transforms default synchronous and asynchronous results once and retains the Tool name" do
    tool_class.execution_mode :cooperative
    calls = []
    derived = described_class.with_result_transform(tool_class) do |value, name, args|
      calls << [value, name, args]
      "mapped:#{value}"
    end
    expect(derived.new.call({value: "sync"})).to eq("mapped:sync")
    expect(described_class.call_async(tool: derived.new, args: {value: "async"}, submitter: submitter).wait_result).to eq("mapped:async")
    expect(calls).to eq([["sync", "operation-contract", {value: "sync"}], ["async", "operation-contract", {value: "async"}]])
  end
end
