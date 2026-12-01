# frozen_string_literal: true

require "spec_helper"
require "weakref"

RSpec.describe "Subagent Tool contract" do
  let(:source) { Phronomy::Concurrency::PhysicalCompletionTask.deferred(name: "child") }
  let(:child_class) do
    Class.new(Phronomy::Agent::Base) do
      agent_definition id: "unit12-child", version: 1
    end
  end
  let(:parent_class) do
    child = child_class
    Class.new(Phronomy::MultiAgent::Orchestrator) do
      agent_definition id: "unit12-parent", version: 1
      subagent :worker, child
    end
  end
  let(:tool_class) { parent_class._subagent_tool_classes.fetch(0) }
  let(:tool) { tool_class.new }

  let(:reservation) { {phronomy_tool_invocation_id: "slot", execution_id: "parent-execution"} }
  let(:coordinator) { Phronomy::MultiAgent.const_get(:DurableSubagentCoordinator, false) }
  let(:dispatch) { prepare_invocation(parent_class.new).tools.fetch(:dispatch_to_worker) }

  it "defines and executes delegation without loading the concrete Agent Tool" do
    hide_const("Phronomy::Tools::Agent")
    expect(tool_class.superclass).to eq(Phronomy::Tool::Base)
    expect(tool_class.execution_mode).to eq(:cooperative)
    expect(tool.parameters_schema).to include("required" => ["input"])
    expect(Phronomy::Tool::ToolExecutor).not_to receive(:call_async)
    expect(coordinator).to receive(:start).and_return(source)
    result = dispatch.call_async({input: "work"}, config: reservation)
    expect(result).not_to be_done
    source.complete("done")
    expect(result.wait_result).to eq("done")
    expect(result.physical_complete?).to be(false)
    source.mark_physical_complete!
    expect(result.physical_complete?).to be(true)
  end

  def prepare_invocation(parent, config = {})
    invocation = Phronomy::Agent::AgentInvocation.new(agent: parent, input: "work", config: config)
    projection = Struct.new(:tool_classes, :messages).new([tool_class], [])
    parent.send(:prepare_runtime_input, projection, invocation: invocation)
  end

  it "keeps concurrently prepared dispatch Tools bound to their own parents and configs" do
    first, second = Array.new(2) { parent_class.new }
    one = prepare_invocation(first, user_id: "one").tools.fetch(:dispatch_to_worker)
    two = prepare_invocation(second, user_id: "two").tools.fetch(:dispatch_to_worker)

    [[two, second, "two"], [one, first, "one"]].each do |dispatch, owner, id|
      options = {phronomy_tool_invocation_id: "slot", execution_id: id}
      expect(coordinator).to receive(:start).with(parent: owner, parent_execution_id: id,
        tool_invocation_id: "slot", config: options.merge(user_id: id)).and_return(source)
      expect(dispatch.call_async({input: "work"}, config: options)).to equal(source)
    end
  end

  # Regression for Issue #440: cached Tool methods must not retain completed owners.
  it "does not retain the parent or invocation through cached dispatch Tool methods" do
    methods, references = Thread.new do
      parent = parent_class.new
      invocation = prepare_invocation(parent)
      dispatch = invocation.tools.fetch(:dispatch_to_worker)
      parent.unload!
      # Keep only method entries, as a VM method cache may do after dispatch.
      [[:call, :call_async].map { |name| dispatch.method(name).unbind }, [WeakRef.new(parent), WeakRef.new(invocation)]]
    end.value

    3.times { GC.start }
    expect(references.map { |ref| !!ref.weakref_alive? }).to eq([false, false])
    expect(methods.map(&:name)).to eq([:call, :call_async])
  end

  it "rejects missing ownership before acquiring or dispatching a child", :aggregate_failures do
    expect(child_class).not_to receive(:new)
    expect(coordinator).not_to receive(:start)
    tool_class.on_error :suppress
    [-> { tool.execute(input: "work") },
      -> { tool.call({input: "work"}) },
      -> { tool.call_async({input: "work"}, config: reservation).wait_result },
      -> { dispatch.call_async({input: "work"}, config: {execution_id: "parent-execution"}).wait_result },
      -> { dispatch.call_async({input: "work"}, config: {phronomy_tool_invocation_id: "slot"}).wait_result }].each do |call|
      expect(&call).to raise_error(Phronomy::ToolError) { |error| expect(error.code).to eq("multi_agent.subagent_dispatch_unowned") }
    end
  end

  it "refuses a missing durable slot without falling back to a fresh child" do
    expect(child_class).not_to receive(:new)
    result = dispatch.call_async({input: "work"}, config: reservation)
    expect { result.wait_result(timeout: 2) }.to raise_error(Phronomy::ExecutionRehydrationRequiredError)
  end

  it "preserves the Tool schema policy for ordinary calls" do
    expect(tool.call_async({}).wait_result).to include("Schema validation failed")
    tool_class.on_schema_error :raise
    expect { tool.call_async({}).wait_result }.to raise_error(Phronomy::ToolError, /schema error/)
  end

  it "preserves rehydration requirements as Agent outcomes under Tool suppression" do
    tool_class.on_error :suppress
    error = Phronomy::ExecutionRehydrationRequiredError.new("resolve child")
    expect(coordinator).to receive(:start).and_return(source)
    result = dispatch.call_async({input: "work"}, config: reservation)
    source.fail(error)
    expect { result.wait_result }.to raise_error { |actual| expect(actual).to equal(error) }
  end

  it "does not start an ordinary child after cancellation" do
    token = Phronomy::Concurrency::CancellationToken.new.cancel!
    expect(child_class).not_to receive(:new)
    expect { tool.call_async({input: "work"}, cancellation_token: token).wait_result }
      .to raise_error(Phronomy::CancellationError)
  end

  it "still reconciles an admitted durable child after cancellation" do
    token = Phronomy::Concurrency::CancellationToken.new.cancel!
    parent = Object.new
    tool._orchestrator_context = {parent: parent}
    config = {phronomy_tool_invocation_id: "slot", execution_id: "parent-execution"}
    expect(coordinator).to receive(:start).with(parent: parent,
      tool_invocation_id: "slot", parent_execution_id: "parent-execution",
      config: config.merge(cancellation_token: token)).and_return(source)
    expect(child_class).not_to receive(:new)

    expect(tool.call_async({input: "work"}, cancellation_token: token, config: config)).to equal(source)
  end

  it "retains repeated configured transformations of durable child results" do
    tool_class.max_result_size 3
    transform = ->(value, _name, _args) { "#{value}|pass" }
    prepared = Phronomy::Tool::Operation.with_result_transform(tool_class, &transform)
    prepared = Phronomy::Tool::Operation.with_result_transform(prepared, &transform)
    decorated = prepared.new
    decorated._orchestrator_context = {parent: parent_class.new}
    expect(coordinator).to receive(:start).and_return(source)
    result = decorated.call_async({input: "work"}, config: reservation)
    source.complete("abcdef")
    expect(result.wait_result).to eq("abcdef|pass|pass")
  end
end
