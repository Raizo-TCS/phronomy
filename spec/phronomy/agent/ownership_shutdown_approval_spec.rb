# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Agent ownership shutdown at durable approval" do
  let(:approvals) { Queue.new }
  let(:calls) { [] }
  let(:effects) { [] }
  let(:store) { Phronomy::PersistenceComposition.in_memory.agent }
  let(:protected_tool) do
    observed = effects
    Class.new(Phronomy::Tool::Base) do
      tool_name "approval_read"
      description "Read after explicit approval"
      requires_approval true
      define_method(:execute) do
        observed << "approved"
        "approved"
      end
    end
  end
  let(:agent_class) do
    tool = protected_tool
    Class.new(Phronomy::Agent::Base) do
      agent_definition id: "ownership-shutdown-approval", version: 1
      model "offline-model"
      tools tool => nil
    end
  end

  before do
    observed = calls
    adapter = Class.new(Phronomy::LLMAdapter::Base) do
      define_method(:perform_complete) do |request, cancellation_token:|
        observed << request
        if observed.size == 1
          Phronomy::LLMAdapter::Response.new(tool_calls: [
            Phronomy::Tool::CallRequest.new(id: "pending", name: "approval_read", arguments: {})
          ], finish_reason: :tool_calls)
        else
          Phronomy::LLMAdapter::Response.new(content: "approved answer", finish_reason: :stop)
        end
      end
      define_method(:perform_stream) do |request, cancellation_token:, &listener|
        perform_complete(request, cancellation_token: cancellation_token)
      end
    end.new
    Phronomy.configure { |config| config.llm_adapter = adapter }
  end

  def start_wait
    queue = approvals
    agent = agent_class.create(agent_id: "saved-wait", persistence: store,
      on_event: ->(event) { queue << event.payload.fetch(:request) if event.type == :approval_required })
    task = agent.invoke_async("read")
    [agent, task, approvals.pop(timeout: 3).execution_id]
  end

  def hold_cancellation(agent, id, release)
    recorded = Queue.new
    receiver = agent.__execution_environment.receiver
    allow(receiver).to receive(:post).and_wrap_original do |post, message, **options|
      if message.is_a?(Phronomy::Agent::ExecutionCancellation::Command)
        recorded << message.execution_id
        release.pop(timeout: 5) || raise("missing cancellation release")
      end
      post.call(message, **options)
    end
    cancellation = agent.cancel_async(id)
    expect(recorded.pop(timeout: 3)).to eq(id)
    expect(store.cancellation_requested?(agent_id: agent.agent_id, execution_id: id)).to be(true)
    cancellation
  end

  it "requires an approval listener only while a standalone wait still needs an answer" do
    agent, original, id = start_wait
    expect(Phronomy.reset_runtime!(timeout: 3).cleanup_complete?).to be(true)
    expect { original.wait_result(timeout: 2) }.to raise_error(Phronomy::ExecutionRehydrationRequiredError)
    expect { agent_class.load(agent.agent_id, persistence: store) }
      .to raise_error(Phronomy::ConfigurationError, /pending approval/)
    store.request_cancellation(agent_id: agent.agent_id, execution_id: id)
    agent_class.load(agent.agent_id, persistence: store)
    expect(Phronomy.reset_runtime!(timeout: 3).cleanup_complete?).to be(true)
    expect(store.executions.load(id).status).to eq(:cancelled)
    expect(effects).to be_empty
    expect(calls.size).to eq(1)
  end

  it "drains an accepted cancellation write and its notification before closing the owner" do
    agent, original, id = start_wait
    release = Queue.new
    ownership = agent.__execution_environment.ownership
    cancellation = hold_cancellation(agent, id, release)
    expect(ownership.wait_until_idle(Process.clock_gettime(Process::CLOCK_MONOTONIC))).to be(false)
    allow(ownership).to receive(:wait_until_idle).and_wrap_original do |wait, deadline|
      release << true
      wait.call(deadline)
    end
    result = Phronomy.reset_runtime!(timeout: 3)
    expect(result.cleanup_complete?).to be(true)
    expect(result.event_loop_status).to eq(:terminated)
    expect(cancellation.wait_result(timeout: 2).cancellation_requested).to be(true)
    expect { original.wait_result(timeout: 2) }.to raise_error(Phronomy::CancellationError)
    expect(store.executions.load(id).status).to eq(:cancelled)
    expect(effects).to be_empty
  ensure
    release&.push(true)
  end

  it "leaves the durable marker for recovery if the cancellation reaches a stopping Runtime" do
    agent, original, id = start_wait
    release = Queue.new
    runtime = Phronomy::Runtime.instance
    cancellation = hold_cancellation(agent, id, release)
    allow(runtime).to receive(:shutdown_resources).and_wrap_original do |stop, loop_owner, **options|
      release << true
      cancellation.wait_result(timeout: 3)
      stop.call(loop_owner, **options)
    end
    result = runtime.shutdown(timeout: 0, cancel_grace: 3)
    expect(result.event_loop_status).to eq(:terminated)
    expect(result.error).to be_nil
    expect { original.wait_result(timeout: 2) }.to raise_error(Phronomy::ExecutionRehydrationRequiredError)
    expect(store.executions.load(id).status).to eq(:suspended)
    expect(store.cancellation_requested?(agent_id: agent.agent_id, execution_id: id)).to be(true)
    expect(effects).to be_empty
  ensure
    release&.push(true)
    runtime&.reconcile_shutdown if result && !result.cleanup_complete?
  end

  it "completes ordinary reset while a caller still holds its closed durable-wait observation" do
    queue = approvals
    agent = agent_class.create(agent_id: "saved-wait", persistence: store,
      on_event: ->(event) { queue << event.payload.fetch(:request) if event.type == :approval_required })
    ownership = Phronomy::Agent::EngineEnvironment.current.ownership
    releasing, finish = Queue.new, Queue.new
    # Schedule the caller's return after shutdown has reached its final seal.
    # The synchronous facade holds its own passive lease around the saved job.
    allow(ownership).to receive(:release_operation).and_wrap_original do |release, owner, token|
      if Thread.current[:stopped_saved_wait_caller]
        releasing << true
        finish.pop(timeout: 4) || raise("missing caller release")
      end
      release.call(owner, token)
    end
    caller = Thread.new do
      Thread.current[:stopped_saved_wait_caller] = true
      agent.invoke("read")
    rescue Phronomy::ExecutionRehydrationRequiredError => error
      error
    end
    request = approvals.pop(timeout: 3)
    expect(store.executions.load(request.execution_id).status).to eq(:suspended)
    expect(Phronomy.reset_runtime!(timeout: 1).cleanup_complete?).to be(true)
    expect(releasing.pop(timeout: 2)).to be(true)
    finish << true
    expect(caller.value).to be_a(Phronomy::ExecutionRehydrationRequiredError)
    expect(effects).to be_empty
    resumed = agent_class.load("saved-wait", persistence: store,
      on_event: ->(event) { queue << event.payload.fetch(:request) if event.type == :approval_required })
    restored = approvals.pop(timeout: 3)
    expect(restored.id).to eq(request.id)
    expect(resumed.agent_id).to eq(agent.agent_id)
  ensure
    finish&.push(true)
    caller&.join(2)
  end

  %i[invoke invoke_async stream stream_async].each do |operation|
    it "stops #{operation} at its saved wait and resumes approval after reload" do
      notifications = approvals
      adapter = Phronomy.configuration.llm_adapter
      agent = agent_class.create(agent_id: "waiting", persistence: store,
        on_event: ->(event) { notifications << event.payload.fetch(:request) if event.type == :approval_required })
      task = nil
      waiting = if operation.to_s.end_with?("_async")
        task = agent.public_send(operation, "read")
        nil
      else
        Thread.new do
          agent.public_send(operation, "read")
        rescue => error
          error
        end
      end
      request = approvals.pop(timeout: 3)
      expect(request).not_to be_nil
      expect(store.executions.load(request.execution_id).status).to eq(:suspended)
      expect(effects).to be_empty

      result = Phronomy.reset_runtime!(timeout: 1)

      expect(result.cleanup_complete?).to be(true)
      if waiting
        expect(waiting.join(2)).not_to be_nil
        expect(waiting.value).to be_a(Phronomy::ExecutionRehydrationRequiredError)
      else
        expect { task.wait_result }.to raise_error(Phronomy::ExecutionRehydrationRequiredError)
      end
      expect { agent.add_knowledge("obsolete owner") }.to raise_error(Phronomy::RuntimeShutdownError)
      Phronomy.configure { |config| config.llm_adapter = adapter }
      replacement = agent_class.load("waiting", persistence: store,
        on_event: ->(event) { notifications << event.payload.fetch(:request) if event.type == :approval_required })
      restored = approvals.pop(timeout: 3)
      expect(restored.id).to eq(request.id)
      expect(restored.execution_id).to eq(request.execution_id)
      answer = replacement.approve(restored.execution_id, approval_request_id: restored.id)
      expect(answer.fetch(:output)).to eq("approved answer")
      expect(effects).to eq(["approved"])
      expect(calls.size).to eq(2)
      expect(store.executions.load(request.execution_id).status).to eq(:completed)
    ensure
      waiting&.join(2)
    end
  end
end
