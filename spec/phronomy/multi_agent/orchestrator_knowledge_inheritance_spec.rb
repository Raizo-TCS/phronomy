# frozen_string_literal: true

require "spec_helper"
require_relative "support/durable_coordination"

RSpec.describe "Orchestrator Knowledge inheritance" do
  def knowledge_capturing_agent
    received = []
    agent_class = Class.new(Phronomy::Agent::Base) do
      agent_definition id: "orchestrator-knowledge-capture", version: 1

      define_method(:invoke) do |input, config: {}, invocation_context: nil, on_event: nil|
        knowledge = journal_projection.context_records.filter_map do |record|
          next unless record.kind == :knowledge

          {
            content: persistence.contents.fetch_text(record.content_ref),
            metadata: record.metadata
          }
        end
        received << {input: input, knowledge: knowledge}
        {output: "ok", messages: []}
      end

      define_method(:invoke_async) do |input, config: {}, invocation_context: nil, on_tool_approval_required: nil, on_event: nil|
        t = Phronomy::AsyncResult.new(name: "knowledge-capture")
        Thread.new do
          t.complete(invoke(input, config: config,
            invocation_context: invocation_context, on_event: on_event))
        rescue => e
          t.fail(e)
        end
        t
      end
    end

    [agent_class, received]
  end

  def build_orchestrator(klass = Class.new(Phronomy::MultiAgent::Orchestrator) { agent_definition id: "orchestrator", version: 1 })
    agent = klass.new
    agent.add_knowledge(
      "Customer tier: enterprise",
      metadata: {"origin" => "customer_profile"}
    )
    agent
  end

  let(:expected_knowledge) do
    [
      {
        content: "Customer tier: enterprise",
        metadata: {"origin" => "customer_profile"}
      }
    ]
  end

  describe "#subagent" do
    it "inherits active parent Knowledge by default, including metadata" do
      child_class, received = knowledge_capturing_agent
      orchestrator = build_orchestrator

      orchestrator.subagent(child_class, "task")

      expect(received).to eq(
        [{input: "task", knowledge: expected_knowledge}]
      )
    end

    it "supports explicit Knowledge isolation" do
      child_class, received = knowledge_capturing_agent
      orchestrator = build_orchestrator

      orchestrator.subagent(
        child_class,
        "isolated task",
        inherit_knowledge: false
      )

      expect(received).to eq(
        [{input: "isolated task", knowledge: []}]
      )
    end

    it "does not read parent Knowledge when inheritance is disabled" do
      child_class, received = knowledge_capturing_agent
      orchestrator = build_orchestrator
      expect(orchestrator).not_to receive(:active_knowledge_snapshot)

      orchestrator.subagent(
        child_class,
        "isolated task",
        inherit_knowledge: false
      )

      expect(received).to eq(
        [{input: "isolated task", knowledge: []}]
      )
    end

    it "inherits only currently active Knowledge" do
      child_class, received = knowledge_capturing_agent
      orchestrator = Class.new(Phronomy::MultiAgent::Orchestrator) { agent_definition id: "orchestrator", version: 1 }.new(
        knowledge: ["obsolete knowledge"]
      )
      orchestrator.clear_knowledge!
      orchestrator.add_knowledge("current knowledge")

      orchestrator.subagent(child_class, "task")

      expect(received.first[:knowledge].map { |entry| entry[:content] })
        .to eq(["current knowledge"])
    end
  end

  describe "#dispatch_parallel" do
    it "inherits Knowledge by default and allows a task-level opt-out" do
      child_class, received = knowledge_capturing_agent
      orchestrator = build_orchestrator

      orchestrator.dispatch_parallel(
        {agent: child_class, input: "shared"},
        {
          agent: child_class,
          input: "isolated",
          inherit_knowledge: false
        }
      )

      by_input = received.to_h { |entry| [entry[:input], entry[:knowledge]] }
      expect(by_input.fetch("shared")).to eq(expected_knowledge)
      expect(by_input.fetch("isolated")).to eq([])
    end

    it "supports a call-wide Knowledge opt-out without reading parent Knowledge" do
      child_class, received = knowledge_capturing_agent
      orchestrator = build_orchestrator
      expect(orchestrator).not_to receive(:active_knowledge_snapshot)

      orchestrator.dispatch_parallel(
        {agent: child_class, input: "a"},
        {agent: child_class, input: "b"},
        inherit_knowledge: false
      )

      expect(received.map { |entry| entry[:knowledge] })
        .to all(eq([]))
    end

    it "does not read parent Knowledge when every task opts out" do
      child_class, received = knowledge_capturing_agent
      orchestrator = build_orchestrator
      expect(orchestrator).not_to receive(:active_knowledge_snapshot)

      orchestrator.dispatch_parallel(
        {agent: child_class, input: "a", inherit_knowledge: false},
        {agent: child_class, input: "b", inherit_knowledge: false}
      )

      expect(received.map { |entry| entry[:knowledge] })
        .to all(eq([]))
    end

    it "captures one snapshot when a task opts in against a call-wide opt-out" do
      child_class, received = knowledge_capturing_agent
      orchestrator = build_orchestrator
      expect(orchestrator).to receive(:active_knowledge_snapshot).once.and_call_original

      orchestrator.dispatch_parallel(
        {agent: child_class, input: "isolated"},
        {agent: child_class, input: "shared", inherit_knowledge: true},
        inherit_knowledge: false
      )

      by_input = received.to_h { |entry| [entry[:input], entry[:knowledge]] }
      expect(by_input.fetch("isolated")).to eq([])
      expect(by_input.fetch("shared")).to eq(expected_knowledge)
    end
  end

  describe "#dispatch_parallel with homogeneous inputs" do
    it "inherits parent Knowledge for every generated subagent" do
      child_class, received = knowledge_capturing_agent
      orchestrator = build_orchestrator

      orchestrator.dispatch_parallel(
        *%w[a b].map { |input| {agent: child_class, input: input} }
      )

      expect(received.length).to eq(2)
      expect(received.map { |entry| entry[:knowledge] })
        .to all(eq(expected_knowledge))
    end

    it "does not read parent Knowledge when inheritance is disabled" do
      child_class, received = knowledge_capturing_agent
      orchestrator = build_orchestrator
      expect(orchestrator).not_to receive(:active_knowledge_snapshot)

      orchestrator.dispatch_parallel(
        *%w[a b].map { |input| {agent: child_class, input: input} },
        inherit_knowledge: false
      )

      expect(received.map { |entry| entry[:knowledge] })
        .to all(eq([]))
    end
  end

  describe ".subagent DSL" do
    include_context "durable coordination runtime"

    [true, false].each do |inherit|
      it "captures Knowledge in the durable child slot with inherit_knowledge: #{inherit}" do
        child = worker
        parent_type = Class.new(Phronomy::MultiAgent::Orchestrator) do
          agent_definition id: "knowledge-parent", version: 1
          model "gpt-4o-mini"
          provider :openai
          subagent :worker, child, inherit_knowledge: inherit
        end
        parent = parent_type.create(persistence: store.agent, coordination_store: store.multi_agent)
        parent.add_knowledge("current knowledge", metadata: {"source" => "parent"})
        LLMStub.activate(responses: [LLMStub.tool_call_response("dispatch_to_worker", {input: "work"}), "child", "parent"])
        result = parent.invoke("plan")
        execution_id = result.fetch(:execution_id)
        extension = store.agent.execution_extension(agent_id: parent.agent_id, execution_id: execution_id,
          binding_key: "phronomy.subagent")
        slot = store.multi_agent.contents.fetch_json(extension.state_ref).fetch("children").fetch(0)
        expect(slot.fetch("knowledge")).to eq(inherit ? [{"content" => "current knowledge", "metadata" => {"source" => "parent"}}] : [])
        expect(parent.unload_with_completed_child!(execution_id, execution_id: slot.fetch("execution_id"))).to be(true)
      end
    end

    it "stores the Knowledge inheritance policy in registered_subagents" do
      child_class, = knowledge_capturing_agent
      orchestrator_class = Class.new(Phronomy::MultiAgent::Orchestrator) do
        subagent :inheriting, child_class
        subagent :isolated, child_class, inherit_knowledge: false
      end

      expect(orchestrator_class.registered_subagents.fetch(:inheriting))
        .to include(inherit_knowledge: true)
      expect(orchestrator_class.registered_subagents.fetch(:isolated))
        .to include(inherit_knowledge: false)
    end
  end
end
