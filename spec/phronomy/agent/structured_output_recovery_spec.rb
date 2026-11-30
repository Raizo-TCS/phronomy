# frozen_string_literal: true

require "spec_helper"
require_relative "../multi_agent/support/durable_coordination"

RSpec.describe "Structured output saved continuation (F4; no replay of confirmed Tool effects)" do
  include_context "durable coordination runtime"
  let(:schema) { {type: "object", properties: {answer: {type: "string"}}, required: ["answer"], additionalProperties: false} }

  # Arm the storage failure only after the complete Provider/Tool history. All
  # ordinary reads and writes, including final transcript hydration, stay real.
  def lose_read_after_output(agent, contents, content_ref)
    armed = false
    agent.add_output_filter(->(value) {
      armed = true
      value
    })
    allow(contents).to receive(:fetch).and_wrap_original do |original, reference|
      raise IOError, "fixed content unavailable after output" if armed && reference == content_ref
      original.call(reference)
    end
  end

  it "completes a standalone Agent without fetching context used only by participants" do
    agent = worker.create(persistence: store.agent)
    context = {"account" => "research"}
    context_ref = store.agent.contents.put_json(context)
    lose_read_after_output(agent, store.agent.contents, context_ref)
    llm = LLMStub.activate(responses: ["finished"])
    result = agent.invoke("input", config: {durable_context: context})
    saved = store.agent.executions.load(result.fetch(:execution_id))
    expect(saved.status).to eq(:completed)
    expect(saved.metadata.fetch("durable_context_ref")).to eq(context_ref)
    expect(result.fetch(:output)).to eq("finished")
    expect(llm.calls.length).to eq(1)
  end

  %i[native none].each do |delivery|
    it "uses the admitted #{delivery} contract after the Tool and final Provider have run" do
      executed = 0
      tool = Class.new(Phronomy::Tool::Base) do
        tool_name "schema_probe"
        description "Count Tool work"
        define_method(:execute) {
          executed += 1
          "done"
        }
      end
      worker.tools tool => nil
      agent = worker.create(persistence: store.agent)
      schema_ref = Phronomy::Agent::OutputContract.new(schema).metadata(store.agent.contents)
        .fetch("output_contract").fetch("schema_ref")
      lose_read_after_output(agent, store.agent.contents, schema_ref)
      llm = LLMStub.activate(responses: [LLMStub.tool_call_response("schema_probe", {}), '{"answer":"saved"}'])
      result = agent.invoke("input", output_schema: schema, schema_delivery: delivery)
      expect(result.fetch(:output)).to eq("answer" => "saved")
      expect(store.agent.executions.load(result.fetch(:execution_id)).status).to eq(:completed)
      expect(llm.calls.size).to eq(2)
      expect(executed).to eq(1)
    end

    it "pins the schema and #{delivery} through approval, reconstruction and the final model turn" do
      calls = 0
      tool = Class.new(Phronomy::Tool::Base) do
        tool_name "protected_operation"
        description "Count approved execution"
        requires_approval true
        define_method(:execute) {
          calls += 1
          "done"
        }
      end
      worker.tools tool => nil
      approvals = Queue.new
      listener = ->(event) { approvals << event.payload.fetch(:request) if event.type == :approval_required }
      original = worker.create(agent_id: "structured-approval", persistence: store.agent, on_event: listener)
      first = LLMStub.activate(responses: [LLMStub.tool_call_response("protected_operation", {})])
      original.invoke_async("input", output_schema: schema, schema_delivery: delivery)
      request = Timeout.timeout(3) { approvals.pop }
      pinned = store.agent.executions.load(request.execution_id).metadata.fetch("output_contract")
      schema[:properties][:answer][:type] = "number"
      expect(calls).to eq(0)
      recovered = reboot(store.snapshot)
      llm = LLMStub.activate(responses: ['{"answer":"approved"}'])
      loaded = worker.load(original.agent_id, persistence: recovered.agent, on_event: listener)
      lose_read_after_output(loaded, recovered.agent.contents, pinned.fetch("schema_ref"))
      restored = Timeout.timeout(3) { approvals.pop }
      result = loaded.approve(request.execution_id, approval_request_id: restored.id, approved: true)
      expect(result[:output]).to eq("answer" => "approved")
      expect(calls).to eq(1)
      if delivery == :native
        expect(llm.calls.first.dig("response_format", "json_schema", "schema", "properties", "answer", "type")).to eq("string")
      else
        expect(first.calls.first).not_to have_key("response_format")
        expect(llm.calls.first).not_to have_key("response_format")
      end
      expect(recovered.agent.executions.load(request.execution_id).metadata.fetch("output_contract")).to eq(pinned)
      expect(first.calls.length).to eq(1)
      expect(llm.calls.length).to eq(1)
    end
  end

  [:stop, :length].each do |reason|
    it "restores saved #{reason} Provider facts before final output validation, without another request" do
      agent = worker.create(agent_id: "structured-resolution", persistence: store.agent)
      before_provider = nil
      store.after_commit = proc do |current|
        run = current.agent.runs(agent.agent_id).first
        before_provider ||= current.snapshot if run&.phase == :calling_llm
      end
      LLMStub.activate(responses: ['{"answer":"initial"}'])
      agent.invoke("input", output_schema: schema)
      backend = reboot(before_provider)
      unresolved = Queue.new
      loaded = worker.load(agent.agent_id, persistence: backend.agent,
        on_event: ->(event) { unresolved << event.payload if event.type == :recovery_resolution_required })
      event = Timeout.timeout(3) { unresolved.pop }
      id = event.fetch(:execution_id)
      saved_response = nil
      backend.after_commit = proc do |current|
        run = current.agent.executions.load(id)
        saved_response ||= current.snapshot if run.phase == :recovery_provider_completed
      end
      llm = LLMStub.activate(responses: ["must not replay"])
      response = Phronomy::LLMAdapter::Response.new(content: '{"answer":"resolved"}', finish_reason: reason)
      task = loaded.resolve_async(id, expected_execution_revision: event.fetch(:execution_revision),
        subject: event.fetch(:subject), outcome: :succeeded, result: response.to_h)
      if reason == :stop
        expect(task.wait_result(timeout: 3)[:output]).to eq("answer" => "resolved")
      else
        expect { task.wait_result(timeout: 3) }.to raise_error(Phronomy::Agent::OutputError) { |e| expect(e.reason).to eq("length") }
      end
      expect(llm.calls).to be_empty
      backend = reboot(saved_response)
      terminal = Queue.new
      llm = LLMStub.activate(responses: ["must not replay"])
      worker.load(agent.agent_id, persistence: backend.agent,
        on_event: ->(e) { terminal << e if %i[done error].include?(e.type) })
      outcome = Timeout.timeout(3) { terminal.pop }
      expect(outcome.type).to eq((reason == :stop) ? :done : :error)
      expect(llm.calls).to be_empty
      expect(backend.agent.executions.load(id).status).to eq((reason == :stop) ? :completed : :failed)
    end
  end
  it "does not repeat a completed Tool to repair invalid final output" do
    calls = 0
    tool = Class.new(Phronomy::Tool::Base) do
      tool_name "once_only"
      description "One confirmed effect"
      define_method(:execute) {
        calls += 1
        "done"
      }
    end
    worker.tools tool => nil
    agent = worker.create(persistence: store.agent)
    llm = LLMStub.activate(responses: [LLMStub.tool_call_response("once_only", {}), "broken output"])
    execution_id = nil
    expect { agent.invoke("input", output_schema: schema) }.to raise_error(Phronomy::Agent::OutputError) { |error| execution_id = error.execution_id }
    expect(calls).to eq(1)
    expect(llm.calls.length).to eq(2)
    saved_error = store.agent.result(execution_id).fetch(:error)
    backend = reboot(store.snapshot)
    resumed_llm = LLMStub.activate(responses: ["must not replay"])
    loaded = worker.load(agent.agent_id, persistence: backend.agent)
    result = loaded.resume(execution_id)
    expect(result).to include(agent_id: agent.agent_id, execution_id: execution_id,
      status: :failed, phase: :failed, output: nil, result: nil, error: saved_error)
    expect(result[:error]).to include("class" => "Phronomy::Agent::OutputError",
      "reason" => "invalid_json", "raw_output" => "broken output")
    expect(calls).to eq(1)
    expect(llm.calls.length).to eq(2)
    expect(resumed_llm.calls).to be_empty
  end
end
