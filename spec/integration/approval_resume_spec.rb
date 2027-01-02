# frozen_string_literal: true

require_relative "spec_helper"
require_relative "support/factors"
require_relative "support/llm_stub"

# Group 30: Approval Resume
#
# ACS-16 / CG-09 contract:
# - SUSPENDED is a nonterminal Agent execution state.
# - The original invoke_async AsyncResult remains pending through suspension.
# - approval-required notification is delivered through the Agent-incarnation
#   on_event listener and carries execution_id/request id.
# - An accepted approve_async AsyncResult is distinct but observes the same logical
#   execution's terminal outcome.
# - Invalid approval fails only that approval AsyncResult.

RSpec.describe "Group 30: Approval Resume", :integration do
  after do
    LLMStub.deactivate
    Phronomy.reset_runtime!
  rescue
    nil
  end

  describe "no policy; approved; single approval tool" do
    let(:tool_class) { IntegrationFactors.approval_tool(result_value: "tool_result_001") }
    let(:agent_class) { IntegrationFactors.approval_resume_agent(tool_class) }
    let(:approvals) { Queue.new }
    let(:agent) do
      agent_class.new(
        on_event: ->(event) {
          approvals << event.payload.fetch(:request) if event.type == :approval_required
        }
      )
    end

    before do
      @llm = LLMStub.activate(responses: [
        LLMStub.tool_call_response("approval_required_tool", {query: "run it"}),
        "The tool ran successfully."
      ])
    end

    it "uses the caller's policy and derived identity at the tool approval boundary" do
      evaluated = Queue.new
      policy = ->(request) {
        evaluated << request.invocation_context
        :allow
      }
      original = Phronomy::Concurrency::CancellationToken.new
      parent = Phronomy::InvocationContext.new(user_id: "reviewer", token_budget: 512, cancellation_token: original,
        task_id: "job", approval_policy: policy)
      aggregate = Phronomy::Invocation.compose_async([agent], invocation_context: parent) do |worker, execution|
        execution.start_child(parent_task_id: "root") do |context, token|
          worker.invoke_async("Please use the approval tool", invocation_context: context,
            config: {cancellation_token: token})
        end
      end
      outcome = aggregate.wait_result(timeout: 5).first
      expect(outcome.error).to be_nil
      expect(outcome.value.fetch(:output)).to eq("The tool ran successfully.")
      expect(parent.cancellation_token).to equal(original)
      expect(parent.parent_task_id).to be_nil
      expect(parent.__execution_scope).to be_nil
      expect(original).not_to be_cancelled
      expect(evaluated.pop(true)).to eq(user_id: "reviewer", task_id: "job", parent_task_id: "root", token_budget: 512)
      expect(evaluated).to be_empty
      expect(approvals).to be_empty
    end

    it "rejects a live execution handle before the approval policy runs" do
      evaluated = Queue.new
      policy = ->(request) {
        evaluated << request
        :allow
      }
      handle = Phronomy::AsyncResult.completed(:value)
      task = agent.invoke_async("Please use the approval tool",
        invocation_context: Phronomy::InvocationContext.new(approval_policy: policy),
        config: {approval_context: {nested: [handle]}})
      expect { task.wait_result(timeout: 5) }
        .to raise_error(Phronomy::ConfigurationError, /Phronomy-managed live domain object/)
      expect(evaluated).to be_empty
      expect(approvals).to be_empty
    end

    it "suppresses approval if cancellation reached the owner after the save but before publication" do
      saved = Queue.new
      release = Queue.new
      received = Queue.new
      allow_any_instance_of(Phronomy::Agent::ExecutionOutcomeCommitter)
        .to receive(:commit_outcome).and_wrap_original do |write, operation, **options|
          outcome = write.call(operation, **options)
          if outcome.type == :suspended
            saved << outcome.execution.execution_id
            release.pop
          end
          outcome
        end
      allow_any_instance_of(Phronomy::Agent::ExecutionCancellation)
        .to receive(:deliver_on_event_loop).and_wrap_original do |deliver, command|
          deliver.call(command)
          received << command.execution_id
        end

      token = Phronomy::Concurrency::CancellationToken.new
      original = agent.invoke_async("Please use the approval tool", config: {cancellation_token: token})
      id = Timeout.timeout(5) { saved.pop }
      expect(agent.cancel_async(id).wait_result(timeout: 5).cancellation_requested).to be(true)
      expect(Timeout.timeout(5) { received.pop }).to eq(id)
      release << true
      expect { original.wait_result(timeout: 5) }.to raise_error(Phronomy::CancellationError)
      expect(approvals).to be_empty
      expect(agent.persistence.executions.load(id).status).to eq(:cancelled)
    ensure
      release << true
    end

    it "keeps invoke_async pending while the execution is durably suspended" do
      task = agent.invoke_async("Please use the approval tool")
      request = approvals.pop

      expect(task).not_to be_done
      expect(request.execution_id).to be_a(String)
      expect(request.execution_id).not_to be_empty
      expect(agent.persistence.executions.load(request.execution_id).status)
        .to eq(:suspended)
    end

    it "keeps a suspended Agent on its owner when the default Runtime changes" do
      task = agent.invoke_async("Please use the approval tool")
      request = approvals.pop(timeout: 5)
      original = agent.__execution_environment
      replacement = Phronomy::Runtime.new
      previous = Phronomy::Runtime.replace_default_for_test(replacement)
      begin
        expect(agent_class.get(agent.agent_id)).to be_nil
        expect(agent.__execution_environment).to equal(original)
        expect(original.registry.agent_execution_owner(request.execution_id).agent).to equal(agent)
        expect(replacement.__event_loop_if_initialized).to be_nil
      ensure
        Phronomy::Runtime.restore_default_for_test(previous)
        replacement.shutdown
      end
      agent.approve_async(request.execution_id, approval_request_id: request.id, approved: true).wait_result(timeout: 5)
      expect(task.wait_result(timeout: 5).fetch(:execution_id)).to eq(request.execution_id)
    end

    it "finds the suspended owner and leaves the Runtime unset after reset" do
      task = agent.invoke_async("Please use the approval tool")
      request = approvals.pop(timeout: 5)
      id = request.execution_id
      expect(agent_class.get(agent.agent_id)).to equal(agent)
      expect(agent_class.live_for_execution(id)).to equal(agent)
      expect(Phronomy::Agent::EngineEnvironment.existing.existing_registry)
        .to equal(agent.__execution_environment.registry)

      agent.approve_async(id, approval_request_id: request.id, approved: true).wait_result(timeout: 5)
      expect(task.wait_result(timeout: 5).fetch(:execution_id)).to eq(id)
      expect(Phronomy.reset_runtime!).to be_clean

      expect(agent_class.get(agent.agent_id)).to be_nil
      expect(agent_class.reconcile_identity(agent.agent_id, persistence: agent.persistence)).to be_nil
      expect { agent_class.live_for_execution(id) }.to raise_error(Phronomy::ExecutionRehydrationRequiredError)
      expect(Phronomy::Runtime.default_if_initialized_for_test).to be_nil

      restored = agent_class.load(agent.agent_id, persistence: agent.persistence)
      expect(agent_class.get(agent.agent_id)).to equal(restored)
    end

    it "settles original and approval Tasks with the same terminal execution" do
      original = agent.invoke_async("Please use the approval tool")
      request = approvals.pop

      approval = agent.approve_async(
        request.execution_id,
        approval_request_id: request.id,
        approved: true
      )

      expect(approval).not_to equal(original)
      original_result = original.wait_result
      approval_result = approval.wait_result
      expect(original_result[:output]).to be_a(String)
      expect(original_result[:output]).not_to be_empty
      expect(approval_result[:output]).to eq(original_result[:output])
      expect(approval_result[:execution_id]).to eq(original_result[:execution_id])
    end

    it "fails a stale approval without settling the original invocation AsyncResult" do
      original = agent.invoke_async("Please use the approval tool")
      request = approvals.pop

      stale = agent.approve_async(
        request.execution_id,
        approval_request_id: "stale",
        approved: true
      )
      expect { stale.wait_result }.to raise_error(ArgumentError, /does not match/)
      expect(original).not_to be_done

      agent.approve_async(
        request.execution_id,
        approval_request_id: request.id,
        approved: true
      ).wait_result
      expect(original.wait_result[:output]).to be_a(String)
    end
  end

  describe "no policy; denied; multiple approval tools" do
    let(:tool_class_a) { IntegrationFactors.approval_tool(result_value: "first_tool_result") }
    let(:tool_class_b) { IntegrationFactors.second_approval_tool(result_value: "second_tool_result") }
    let(:agent_class) { IntegrationFactors.approval_resume_agent(tool_class_a, tool_class_b) }
    let(:approvals) { Queue.new }
    let(:agent) do
      agent_class.new(
        on_event: ->(event) {
          approvals << event.payload.fetch(:request) if event.type == :approval_required
        }
      )
    end

    before do
      @llm = LLMStub.activate(responses: [
        LLMStub.tool_call_response("approval_required_tool", {query: "deny it"})
      ])
    end

    it "retains the raw rejected batch but sends only completed exchanges after reload" do
      tool_names = %w[approval_required_tool second_approval_required_tool]
      calls = tool_names.map do |name|
        {"id" => "denied-#{name}", "type" => "function",
         "function" => {"name" => name, "arguments" => '{"query":"deny"}'}}
      end
      batch = {"id" => "batch", "object" => "chat.completion", "model" => "stub-model", "choices" => [
        {"index" => 0, "message" => {"role" => "assistant", "tool_calls" => calls}, "finish_reason" => "tool_calls"}
      ]}
      llm = LLMStub.activate(responses: [
        LLMStub.tool_call_response("approval_required_tool", {query: "allow"}), batch, "next answer"
      ])
      original = agent.invoke_async("Run two batches")
      first = approvals.pop
      accepted = agent.approve_async(first.execution_id, approval_request_id: first.id)
      second = approvals.pop
      expect(second.items.map(&:tool_call_id)).to match_array(calls.map { |call| call.fetch("id") })
      agent.approve(second.execution_id, approval_request_id: second.id, approved: false)
      expect(original.wait_result[:rejected]).to be(true)
      expect(accepted.wait_result[:rejected]).to be(true)

      id, store = agent.agent_id, agent.persistence
      agent.unload!
      loaded = agent_class.load(id, persistence: store)
      denied_ids = second.items.map(&:tool_call_id)
      raw = loaded.transcript_messages
      expect(raw.flat_map { |message| message.tool_calls.map(&:id) }).to include(*denied_ids)
      expect(raw.filter_map(&:tool_call_id)).to contain_exactly(first.items.first.tool_call_id)
      expect(loaded.invoke("Next request").fetch(:output)).to eq("next answer")

      sent = llm.last_messages
      tool_requests = sent.flat_map { |message| Array(message["tool_calls"]).map { |call| call.fetch("id") } }
      expect(tool_requests).to contain_exactly(first.items.first.tool_call_id)
      expect(sent.filter_map { |message| message["tool_call_id"] }).to eq(tool_requests)
      expect(sent.filter_map { |message| message["content"] }).to include("Run two batches", "Next request")
    end

    it "returns the same rejected terminal outcome to the original and approval Tasks" do
      original = agent.invoke_async("Try the protected tool")
      request = approvals.pop

      expect(original).not_to be_done

      approval = agent.approve_async(
        request.execution_id,
        approval_request_id: request.id,
        approved: false
      )

      expect(approval.wait_result[:rejected]).to be true
      expect(original.wait_result[:rejected]).to be true
    end
  end

  describe "policy allow; approved; multiple approval tools" do
    let(:tool_class_a) { IntegrationFactors.approval_tool(result_value: "approved_result_a") }
    let(:tool_class_b) { IntegrationFactors.second_approval_tool(result_value: "approved_result_b") }
    let(:agent_class) { IntegrationFactors.approval_resume_agent(tool_class_a, tool_class_b) }
    let(:approvals) { [] }
    let(:agent) do
      agent_class.new(
        on_event: ->(event) {
          approvals << event.payload.fetch(:request) if event.type == :approval_required
        }
      )
    end

    before do
      agent.tool_approval_policy { :allow }
      @llm = LLMStub.activate(responses: [
        LLMStub.tool_call_response("approval_required_tool", {query: "run it"}),
        "Done -- policy allowed the tool."
      ])
    end

    it "does not suspend and does not produce an approval notification" do
      result = agent.invoke("Use the approval tool")

      expect(approvals).to be_empty
      expect(result[:suspended]).to be_falsy
      expect(result[:output]).to be_a(String)
      expect(result[:output]).not_to be_empty
    end
  end

  describe "policy reject; denied; single approval tool" do
    let(:tool_class) { IntegrationFactors.approval_tool(result_value: "should_not_appear") }
    let(:agent_class) { IntegrationFactors.approval_resume_agent(tool_class) }
    let(:approvals) { [] }
    let(:agent) do
      agent_class.new(
        on_event: ->(event) {
          approvals << event.payload.fetch(:request) if event.type == :approval_required
        }
      )
    end

    before do
      agent.tool_approval_policy { :reject }
      @llm = LLMStub.activate(responses: [
        LLMStub.tool_call_response("approval_required_tool", {query: "deny test"})
      ])
    end

    it "rejects before suspension and returns no text output" do
      result = agent.invoke("Use the approval tool please")

      expect(approvals).to be_empty
      expect(result[:rejected]).to be true
      expect(result[:suspended]).to be_falsy
      expect(result[:output]).to be_nil
    end
  end

  describe "synchronous terminal-waiting wrapper" do
    let(:tool_class) { IntegrationFactors.approval_tool(result_value: "tool_result_sync") }
    let(:agent_class) { IntegrationFactors.approval_resume_agent(tool_class) }

    before do
      @llm = LLMStub.activate(responses: [
        LLMStub.tool_call_response("approval_required_tool", {query: "run sync"}),
        "Sync flow completed."
      ])
    end

    it "receives approval notification through the Agent listener and returns only the final result" do
      agent = nil
      agent = agent_class.new(
        on_event: ->(event) {
          next unless event.type == :approval_required

          request = event.payload.fetch(:request)
          agent.approve_async(
            request.execution_id,
            approval_request_id: request.id,
            approved: true
          )
        }
      )

      result = agent.invoke("Use the protected tool")

      expect(result[:output]).to eq("Sync flow completed.")
      expect(result[:suspended]).to be_falsy
    end
  end
end

RSpec.describe "Agent cancellation while suspended", :integration do
  it "completes durable cancellation without an active FSM session" do
    tool = IntegrationFactors.approval_tool
    agent_class = IntegrationFactors.approval_resume_agent(tool)
    queue = Queue.new
    token = Phronomy::Concurrency::CancellationToken.new
    agent = agent_class.new(on_event: ->(event) { queue << event.payload[:request] if event.type == :approval_required })
    LLMStub.activate(responses: [LLMStub.tool_call_response("approval_required_tool", {query: "cancel"})])
    task = agent.invoke_async("request", config: {cancellation_token: token})
    request = Timeout.timeout(5) { queue.pop }
    agent.cancel_async(request.execution_id).wait_result(timeout: 5)
    expect { task.wait_result(timeout: 5) }.to raise_error(Phronomy::CancellationError)
    expect(agent.persistence.executions.load(request.execution_id).status).to eq(:cancelled)
    expect(agent.unload!).to be true
  end
  it "keeps cancellation connected after approval work cannot be submitted" do
    agent_class = IntegrationFactors.approval_resume_agent(IntegrationFactors.approval_tool)
    queue = Queue.new
    token = Phronomy::Concurrency::CancellationToken.new
    agent = agent_class.new(on_event: ->(event) { queue << event.payload[:request] if event.type == :approval_required })
    LLMStub.activate(responses: [LLMStub.tool_call_response("approval_required_tool", {query: "cancel"})])
    task = agent.invoke_async("request", config: {cancellation_token: token})
    request = Timeout.timeout(5) { queue.pop }
    environment = agent.__execution_environment
    rejection = Phronomy::Error.new("queue full")
    allow(environment).to receive(:submit) do |on_rejected:, **_options|
      # A known full queue reports non-admission before raising. An exception
      # alone would leave the save's acceptance unknown and retain recovery.
      on_rejected.call(rejection)
      raise rejection
    end
    response = agent.approve_async(request.execution_id, approval_request_id: request.id, approved: true)
    expect { response.wait_result(timeout: 5) }.to raise_error(Phronomy::Error, "queue full")
    allow(environment).to receive(:submit).and_call_original
    expect(task).not_to be_done
    token.cancel!
    expect { task.wait_result(timeout: 5) }.to raise_error(Phronomy::CancellationError)
    expect(agent.unload!).to be true
  end
end
