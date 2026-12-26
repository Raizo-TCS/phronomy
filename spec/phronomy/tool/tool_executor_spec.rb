# frozen_string_literal: true

require "spec_helper"
require "weakref"

RSpec.describe Phronomy::Tool::ToolExecutor do
  def make_tool(mode)
    klass = Class.new(Phronomy::Tool::Base) do
      description "test tool"
      execution_mode mode
      param :x, type: :string, desc: "input"

      define_method(:execute) { |x:| "#{mode}:#{x}" }
    end
    klass.new
  end

  it "executes cooperative work inline without requesting submission" do
    task = described_class.call_async(tool: make_tool(:cooperative), args: {"x" => "hi"}) do
      raise "unexpected offload"
    end
    expect(task).to be_a(Phronomy::AsyncResult)
    expect(task).to be_done
    expect(task.wait_result).to eq("cooperative:hi")
  end

  it "hands off one callable and returns its original completion handle" do
    tool = make_tool(:offloaded)
    token = Phronomy::Concurrency::CancellationToken.new
    result = Phronomy::AsyncResult.deferred
    submitted = []
    expect(Phronomy::Execution).not_to receive(:submit)
    allow(tool).to receive(:call).and_call_original

    handle = described_class.call_async(tool: tool, args: {"x" => "work"}, cancellation_token: token) do |work|
      submitted << work
      result
    end
    expect(handle).to equal(result)
    expect(submitted.size).to eq(1)
    expect(tool).not_to have_received(:call)
    result.complete(submitted.fetch(0).call)
    expect(handle.wait_result).to eq("offloaded:work")
    expect(tool).to have_received(:call).with({"x" => "work"}, cancellation_token: token).once
  end

  it "keeps direct Base calls on immediate admission with the original cancellation token" do
    tool = make_tool(:offloaded)
    token = Phronomy::Concurrency::CancellationToken.new
    result = Phronomy::AsyncResult.deferred
    expect(Phronomy::Execution).to receive(:submit).with(admission: :immediate, cancellation_token: token).once do |&work|
      result.complete(work.call)
      result
    end
    expect(tool.call_async({"x" => "direct"}, cancellation_token: token)).to equal(result)
    expect(result.wait_result).to eq("offloaded:direct")
  end

  it "keeps the queued callable independent of the submission block's owner" do
    tool = make_tool(:offloaded)
    # Drop the submitting stack while keeping the exact callable a worker would receive.
    work, destination = Thread.new do
      queue = Queue.new
      described_class.call_async(tool: tool, args: {"x" => "later"}) do |job|
        queue << job
        Phronomy::AsyncResult.deferred
      end
      [queue.pop(true), WeakRef.new(queue)]
    end.value

    3.times { GC.start }
    expect(destination.weakref_alive?).to be_falsey
    expect(work.call).to eq("offloaded:later")
  end

  it "accepts CPU-heavy synchronous work as ordinary :offloaded work" do
    tool_class = Class.new(Phronomy::Tool::Base) do
      execution_mode :offloaded
      description "CPU-heavy synthetic tool"
      param :n, type: :integer, desc: "upper bound"

      def execute(n:)
        (1..n).sum
      end
    end

    task = described_class.call_async(tool: tool_class.new, args: {"n" => 10_000}) do |work|
      Phronomy::AsyncResult.completed(work.call)
    end
    expect(task.wait_result).to eq(50_005_000)
  end
end
