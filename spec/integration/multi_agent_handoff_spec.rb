# frozen_string_literal: true

require_relative "spec_helper"
require_relative "support/factors"
require_relative "support/llm_stub"

RSpec.describe "Multi-Agent Handoff", :integration do
  after { LLMStub.deactivate }
  let(:stores) { Phronomy::PersistenceComposition.in_memory }
  before { Phronomy.configure { |c| c.agent_store = stores.agent } }
  after { Phronomy.configure { |c| c.agent_store = nil } }

  def build_agent(definition_id, instructions, persistence: nil)
    klass = Class.new(Phronomy::Agent::Base) do
      agent_definition id: definition_id, version: 1
      model IntegrationFactors::LM_MODEL_26
      provider :openai
      instructions instructions
    end
    persistence ? klass.new(persistence: persistence) : klass.new
  end

  it "rejects the previous HandoffRunner after reset without creating a new Runtime" do
    main = build_agent("handoff-runtime-reset", "Main agent")
    runner = Phronomy::MultiAgent::HandoffRunner.new(persistence: stores.multi_agent, main_agent: main)
    expect(Phronomy.reset_runtime!).to be_clean

    expect { runner.invoke("work") }.to raise_error(Phronomy::RuntimeShutdownError, /previous Runtime/)
    expect { runner.resume("old-run") }.to raise_error(Phronomy::RuntimeShutdownError, /previous Runtime/)
    expect { runner.cancel("old-run") }.to raise_error(Phronomy::RuntimeShutdownError, /previous Runtime/)
    expect(Phronomy::Runtime.default_if_initialized_for_test).to be_nil
  end

  it "runs the main Agent when no Handoff is requested" do
    main = build_agent("cg05-main-no-handoff", "Main agent")
    LLMStub.activate(responses: ["Handled by main."])

    runner = Phronomy::MultiAgent::HandoffRunner.new(persistence: stores.multi_agent, main_agent: main)
    result = runner.invoke("Hello")

    expect(result[:output]).to eq("Handled by main.")
    expect(result[:agent]).to equal(main)
  end

  context "with a contract-only backend" do
    let(:composition) { Phronomy::PersistenceComposition }
    let(:backend) { ContractOnlyBackend.new(composition.resources + [composition.identity_receipt_resource]) }
    let(:stores) { composition.build(backend: backend) }

    it "restores an Agent from the standalone catalog to run it with the full set of stores" do
      standalone = composition.agent(backend: backend)
      agent = build_agent("shared-identity", "Triage", persistence: standalone)
      id = agent.agent_id
      agent.unload!

      restored = agent.class.load(id, persistence: stores.agent)
      LLMStub.activate(responses: ["Ready."])
      runner = Phronomy::MultiAgent::HandoffRunner.new(persistence: stores.multi_agent, main_agent: restored)
      result = runner.invoke("Check status")

      expect(result[:agent]).to equal(restored)
      expect(result[:output]).to eq("Ready.")
      expect(standalone.executions.load(result.fetch(:execution_id)).agent_id).to eq(id)
    end

    it "runs a handoff with durable Agent identities without a backend catalog reader" do
      source = build_agent("contract-source", "Triage", persistence: stores.agent)
      target = build_agent("contract-target", "Billing", persistence: stores.agent)
      edge = Phronomy::MultiAgent::Handoff.new(source_agent: source, target_agent: target)
      name = Phronomy::MultiAgent::HandoffCapabilityFactory.build(edge).tool_name
      LLMStub.activate(responses: [
        LLMStub.tool_call_response(name, {responsibility: "Review this invoice"}),
        "Invoice reviewed."
      ])
      runner = Phronomy::MultiAgent::HandoffRunner.new(persistence: stores.multi_agent,
        main_agent: source, handoffs: [edge])
      result = runner.invoke("Review my invoice")

      expect(result[:agent]).to equal(target)
      expect(result[:output]).to eq("Invoice reviewed.")
      [source, target].each do |agent|
        receipt = stores.agent.transaction { |records| records.identity_receipts.read(agent.agent_id) }
        expect(receipt.kind).to eq(:create)
      end
    end
  end

  it "transfers responsibility without a sentinel Tool result" do
    source = build_agent("cg05-source-once", "Triage agent")
    target = build_agent("cg05-target-once", "Billing agent")
    handoff = Phronomy::MultiAgent::Handoff.new(
      source_agent: source,
      target_agent: target,
      description: "Transfer billing responsibility"
    )
    transport_name = Phronomy::MultiAgent::HandoffCapabilityFactory.build(handoff).tool_name

    LLMStub.activate(responses: [
      LLMStub.tool_call_response(
        transport_name,
        {responsibility: "Investigate the billing discrepancy"}
      ),
      "Billing investigation complete."
    ])

    runner = Phronomy::MultiAgent::HandoffRunner.new(persistence: stores.multi_agent,
      main_agent: source,
      handoffs: [handoff])
    result = runner.invoke("My invoice is wrong.")

    expect(result[:output]).to eq("Billing investigation complete.")
    expect(result[:agent]).to equal(target)
    expect(result).not_to have_key(:handoff_request)
    expect(result.keys.grep(/phronomy_handoff/)).to be_empty
  end

  it "delivers a Handoff with nullable selections without executing a Tool" do
    source = build_agent("handoff-null-source", "Triage agent")
    target = build_agent("handoff-null-target", "Billing agent")
    edge = Phronomy::MultiAgent::Handoff.new(source_agent: source, target_agent: target)
    name = Phronomy::MultiAgent::HandoffCapabilityFactory.build(edge).tool_name
    recorder = LLMStub.activate(responses: [
      LLMStub.tool_call_response(name,
        {responsibility: "Inspect the duplicate charge", include_history: nil, include_knowledge: false}),
      "Reviewed."
    ])
    runner = Phronomy::MultiAgent::HandoffRunner.new(persistence: stores.multi_agent,
      main_agent: source, handoffs: [edge])

    result = runner.invoke("I was charged twice.")

    expect(result[:agent]).to equal(target)
    expect(recorder.calls.size).to eq(2)
    expect(recorder.last_messages.map { |message| message["role"] }).not_to include("tool")
    expect(recorder.last_messages.to_s).to include("Inspect the duplicate charge", "I was charged twice.")
  end

  it "rejects a non-string responsibility without invoking the target" do
    source = build_agent("handoff-invalid-source", "Triage agent")
    target = build_agent("handoff-invalid-target", "Billing agent")
    edge = Phronomy::MultiAgent::Handoff.new(source_agent: source, target_agent: target)
    name = Phronomy::MultiAgent::HandoffCapabilityFactory.build(edge).tool_name
    recorder = LLMStub.activate(responses: [LLMStub.tool_call_response(name, {responsibility: 42}), "Unexpected."])
    runner = Phronomy::MultiAgent::HandoffRunner.new(persistence: stores.multi_agent,
      main_agent: source, handoffs: [edge])

    expect { runner.invoke("Review my bill.") }.to raise_error(Phronomy::HandoffError)
    expect(recorder.calls.size).to eq(1)
  end

  it "supports A to B to C semantic Handoffs in one user turn" do
    a = build_agent("cg05-multihop-a", "Entry agent")
    b = build_agent("cg05-multihop-b", "Intermediate agent")
    c = build_agent("cg05-multihop-c", "Final agent")
    a_to_b = Phronomy::MultiAgent::Handoff.new(
      source_agent: a,
      target_agent: b,
      description: "Transfer to B"
    )
    b_to_c = Phronomy::MultiAgent::Handoff.new(
      source_agent: b,
      target_agent: c,
      description: "Transfer to C"
    )
    a_to_b_name = Phronomy::MultiAgent::HandoffCapabilityFactory.build(a_to_b).tool_name
    b_to_c_name = Phronomy::MultiAgent::HandoffCapabilityFactory.build(b_to_c).tool_name

    recorder = LLMStub.activate(responses: [
      LLMStub.tool_call_response(
        a_to_b_name,
        {responsibility: "B should triage the request"}
      ),
      LLMStub.tool_call_response(
        b_to_c_name,
        {responsibility: "C should finish the request"}
      ),
      "Completed by C."
    ])

    runner = Phronomy::MultiAgent::HandoffRunner.new(persistence: stores.multi_agent,
      main_agent: a,
      handoffs: [a_to_b, b_to_c])
    result = runner.invoke("Original request from the user")

    expect(result[:agent]).to equal(c)
    expect(result[:output]).to eq("Completed by C.")
    expect(recorder.calls.length).to eq(3)
    final_text = recorder.last_messages.map { |message| message["content"] }.compact.join("\n")
    expect(final_text).to include("C should finish the request")
  end

  it "keeps the Target active for the next user turn in the same Runtime" do
    source = build_agent("cg05-source-continuity", "Triage agent")
    target = build_agent("cg05-target-continuity", "Billing agent")
    handoff = Phronomy::MultiAgent::Handoff.new(
      source_agent: source,
      target_agent: target
    )
    transport_name = Phronomy::MultiAgent::HandoffCapabilityFactory.build(handoff).tool_name

    LLMStub.activate(responses: [
      LLMStub.tool_call_response(
        transport_name,
        {responsibility: "Own the billing case"}
      ),
      "First billing answer.",
      "Second billing answer."
    ])

    runner = Phronomy::MultiAgent::HandoffRunner.new(persistence: stores.multi_agent,
      main_agent: source,
      handoffs: [handoff])

    first = runner.invoke("I have a billing problem.")
    second = runner.invoke("I have another detail.")

    expect(first[:agent]).to equal(target)
    expect(second[:agent]).to equal(target)
    expect(second[:output]).to eq("Second billing answer.")
  end

  it "preserves the active Agent when only the Runner facade is recreated" do
    source = build_agent("cg05-source-recreate", "Triage agent")
    target = build_agent("cg05-target-recreate", "Billing agent")
    handoff = Phronomy::MultiAgent::Handoff.new(
      source_agent: source,
      target_agent: target
    )
    transport_name = Phronomy::MultiAgent::HandoffCapabilityFactory.build(handoff).tool_name

    LLMStub.activate(responses: [
      LLMStub.tool_call_response(
        transport_name,
        {responsibility: "Own the billing case"}
      ),
      "First billing answer.",
      "Continued by billing."
    ])

    Phronomy::MultiAgent::HandoffRunner.new(persistence: stores.multi_agent,
      main_agent: source,
      handoffs: [handoff]).invoke("Start")

    recreated = Phronomy::MultiAgent::HandoffRunner.new(persistence: stores.multi_agent,
      main_agent: source,
      handoffs: [handoff])
    result = recreated.invoke("Continue")

    expect(result[:agent]).to equal(target)
    expect(result[:output]).to eq("Continued by billing.")
  end

  it "rejects different Persistence domains before invoking either Agent" do
    source = build_agent("domain-source", "Source", persistence: Phronomy::PersistenceComposition.in_memory.agent)
    target = build_agent("domain-target", "Target", persistence: Phronomy::PersistenceComposition.in_memory.agent)
    edge = Phronomy::MultiAgent::Handoff.new(source_agent: source, target_agent: target)
    expect do
      Phronomy::MultiAgent::HandoffRunner.new(persistence: stores.multi_agent, main_agent: source, handoffs: [edge])
    end.to raise_error(Phronomy::ConfigurationError, /same Agent store/)
  end
end
