# frozen_string_literal: true

require "spec_helper"
require "timeout"
require_relative "../../fixtures/handoff_initial_terminal/offline_fixture"

RSpec.describe "Handoff history release" do
  let(:app) { HandoffTerminalApplication }
  let(:session) { app.open_session(handoff: true) }
  let(:main) { session.fetch(:source) }
  let(:middle) { session.fetch(:target) }
  let(:edge) { session.fetch(:edge) }
  let(:store) { session.fetch(:stores).multi_agent }
  let(:release) { Queue.new }
  let(:entered) { Queue.new }

  def transfer(edge, request)
    binding = Phronomy::MultiAgent::HandoffCapabilityFactory.build(edge)
    Phronomy::LLMAdapter::Response.new(finish_reason: :tool_calls, tool_calls: [
      Phronomy::Tool::CallRequest.new(id: request, name: binding.tool_name, arguments: {"responsibility" => request})
    ])
  end

  def answer(text)
    Phronomy::LLMAdapter::Response.new(content: text, finish_reason: :stop)
  end

  def supply(*responses)
    @adapter = app::OfflineFixture::Adapter.new(responses: responses)
    Phronomy.configure { |configuration| configuration.llm_adapter = @adapter }
  end

  def hold_worker(agent)
    allow_any_instance_of(Phronomy::Agent::ExecutionOutcomeCommitter).to receive(:commit_outcome)
      .and_wrap_original do |original, operation, **options|
      value = original.call(operation, **options)
      if operation.execution.agent_id == agent.agent_id
        entered << operation.execution_id
        release.pop
      end
      value
    end
  end

  def finish_thread
    release << true
    Timeout.timeout(8) { @worker.value }
  end

  after do
    release << true
    @worker&.join(8)
  end

  it "keeps routing and holds after independent resume observes a Target with physical work" do
    runner = session.fetch(:runner)
    hold_worker(middle)
    supply(transfer(edge, "move"), answer("done"))
    @worker = Thread.new { runner.invoke("begin") }
    id = Timeout.timeout(8) { entered.pop }
    entry = store.agent_store.executions.list(main.agent_id).fetch(0).execution_id
    expect(runner.resume(entry)).to include(execution_id: id, output: "done")
    expect(middle.send(:__execution_custody_pending?, id)).to be(true)
    expect { runner.forget_history! }.to raise_error(Phronomy::AgentBusyError)
    expect(store.agent_store.retained_references(agent_id: middle.agent_id)).not_to be_empty
    expect(finish_thread).to include(execution_id: id)
    expect(runner.forget_history!).to be(true)
    expect(@adapter.requests.size).to eq(2)
  end

  it "guards an older Source outside the current pair even for an independent Agent operation" do
    last = app::ReviewAgent.create(persistence: store.agent_store)
    second = Phronomy::MultiAgent::Handoff.new(source_agent: middle, target_agent: last)
    runner = Phronomy::MultiAgent::HandoffRunner.new(main_agent: main, persistence: store, handoffs: [edge, second])
    supply(transfer(edge, "first"), transfer(second, "second"), answer("done"), answer("separate result"))
    expect(runner.invoke("chain")).to include(agent: last)
    hold_worker(main)
    @worker = Thread.new { main.invoke("independent") }
    id = Timeout.timeout(8) { entered.pop }
    expect(store.agent_store.observe_execution(agent_id: main.agent_id, execution_id: id)).to be_terminal
    expect(main.send(:__execution_custody_pending?, id)).to be(true)
    expect { store.forget_handoff(main.agent_id) }.to raise_error(Phronomy::AgentBusyError)
    expect(store.handoff_states.load(main.agent_id).phase).to eq("stable")
    expect(finish_thread).to include(execution_id: id)
    expect(store.forget_handoff(main.agent_id)).to be(true)
    expect(@adapter.requests.size).to eq(4)
  end

  it "closes admission to every retained local Agent during the final durable transaction" do
    runner = session.fetch(:runner)
    supply(transfer(edge, "move"), answer("done"))
    runner.invoke("chain")
    allow_any_instance_of(Phronomy::MultiAgent::HandoffHistoryRelease).to receive(:remove)
      .and_wrap_original do |original, *arguments|
      entered << true
      release.pop
      original.call(*arguments)
    end
    @worker = Thread.new { runner.forget_history! }
    Timeout.timeout(8) { entered.pop }
    expect { runner.invoke("racing turn") }.to raise_error(Phronomy::HandoffError)
    expect { middle.invoke_async("racing Agent").wait_result }.to raise_error(Phronomy::AgentBusyError)
    expect(finish_thread).to be(true)
    expect(middle.class.get(middle.agent_id)).to equal(middle)
    expect(@adapter.requests.size).to eq(2)
  end

  it "retains revised authority and restores every local owner when validation fails" do
    runner = session.fetch(:runner)
    supply(transfer(edge, "move"), answer("done"))
    runner.invoke("chain")
    injected = false
    allow_any_instance_of(Phronomy::MultiAgent::HandoffHistoryRelease).to receive(:remove)
      .and_wrap_original do |original, *arguments|
      unless injected
        injected = true
        store.transaction do |records|
          current = records.handoff_states.load_locked(main.agent_id)
          records.handoff_states.save(main.agent_id, expected_revision: current.handoff_revision,
            state: current.with(metadata: current.metadata.merge("note" => "changed")))
        end
      end
      original.call(*arguments)
    end
    expect { runner.forget_history! }.to raise_error(Phronomy::Persistence::StateConflictError)
    expect(store.handoff_states.load(main.agent_id).metadata["note"]).to eq("changed")
    expect(main.class.get(main.agent_id)).to equal(main)
    expect(middle.class.get(middle.agent_id)).to equal(middle)
    expect(runner.forget_history!).to be(true)
  end

  it "rejects nested transactions and stale Runner generations before removing history" do
    runner = session.fetch(:runner)
    supply(transfer(edge, "move"), answer("done"))
    runner.invoke("chain")
    expect { store.transaction { runner.forget_history! } }.to raise_error(Phronomy::Persistence::TransactionError)
    Phronomy.reset_runtime!
    expect { runner.forget_history! }.to raise_error(Phronomy::RuntimeShutdownError)
    expect { store.forget_handoff(main.agent_id) }.to raise_error(Phronomy::ExecutionRehydrationRequiredError)
    expect(store.handoff_states.load(main.agent_id).phase).to eq("stable")
  end
end
