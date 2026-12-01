# frozen_string_literal: true

require "spec_helper"

RSpec.describe "A synchronous participant prepares approval inside its guarded change" do
  class ApprovalPreparationParticipant
    attr_reader :binding, :approvals, :commits, :execution_id

    def initialize(store, decision)
      @store = store
      @decision = decision
      @binding = Phronomy::Agent::ExecutionExtensionState.new(binding_key: "review", binding_version: 1)
      @approvals = []
      @commits = Hash.new(0)
    end

    def guard_change(change, scope)
      @store.guard_agents(scope, agent_ids: [change.agent_id])
    end

    def change_evidence(change, scope)
      @store.retained_references(agent_id: change.agent_id, scope: scope).map(&:to_h)
    end

    def commit(change)
      @execution_id = change.execution_id
      @commits[change.kind] += 1
      change.coordinator.atomic do |scope|
        guard_change(change, scope)
        change.prepare_in(scope)
        choices = {}
        if change.kind == :terminal && !change.finishing? && @decision != :legacy_wait
          hold(change, scope) if @decision == :changed_evidence
          @approvals << change.prepare_approval_in(scope)
          @approvals << change.prepare_approval_in(scope)
          case @decision
          when :wait
            hold(change, scope)
            choices[:pending] = true
          when :fail
            hold(change, scope)
            choices[:fail_unavailable_approval] = true
          end
        end
        hold(change, scope) if change.finishing?
        change.commit_in(scope, **choices)
      end
    end

    private

    def hold(change, scope)
      @store.retain(Phronomy::Agent::Retention.new(agent_id: change.agent_id,
        execution_id: change.execution_id, owner_key: "review"), scope: scope)
    end
  end

  let(:stores) { Phronomy::PersistenceComposition.in_memory }
  let(:tool) do
    Class.new(Phronomy::Tool::Base) do
      tool_name "send_review"
      description "Record the original review destination"
      param :destination, type: :string, desc: "Original destination"

      def execute(destination:) = destination
    end
  end
  let(:agent_class) do
    command = tool
    Class.new(Phronomy::Agent::Base) do
      agent_definition id: "participant-approval-preparation", version: 1
      model "offline"
      tools command => nil
    end
  end
  let(:projection_error) { IOError.new("approval display source is unavailable") }

  def start(display:, decision: :normal, lose_reply: false, fail_readback: false)
    @provider_calls = 0
    @projection_calls = 0
    @tool_arguments = []
    @events = Queue.new
    original = "warehouse-a"
    replies = [
      Phronomy::LLMAdapter::Response.new(finish_reason: :tool_calls,
        tool_calls: [Phronomy::Tool::CallRequest.new(id: "review-call", name: "send_review", arguments: {destination: original})]),
      Phronomy::LLMAdapter::Response.new(content: "review recorded", finish_reason: :stop)
    ]
    adapter = Phronomy::LLMAdapter::Base.new
    allow(adapter).to receive(:perform_complete) do |_request, cancellation_token:|
      cancellation_token&.raise_if_cancelled!
      @provider_calls += 1
      replies.shift || raise("Unexpected Provider replay")
    end
    Phronomy.configure { |configuration| configuration.llm_adapter = adapter }
    projection = Object.new
    count_projection = -> { @projection_calls += 1 }
    fault = projection_error
    projection.define_singleton_method(:to_h) do
      count_projection.call
      case display
      when :duplicate then {:region => "east", "region" => "west"}
      when :unavailable then raise fault
      else {"region" => display}
      end
    end
    allow_any_instance_of(tool).to receive(:approval_display).and_return(arguments: {"label" => "review"}, facts: {region: projection})
    allow_any_instance_of(tool).to receive(:execute) { |_instance, destination:| @tool_arguments << destination }
    @agent = agent_class.create(persistence: stores.agent, on_event: ->(event) { @events << event.payload.fetch(:request) if event.type == :approval_required })
    @agent.tool_approval_policy { :require_approval }
    @participant = ApprovalPreparationParticipant.new(stores.agent, decision)
    if lose_reply
      lost = false
      allow(@participant).to receive(:commit).and_wrap_original do |commit, change|
        observed = change.kind == :terminal && !change.finishing?
        commit.call(change)
        if observed && !lost
          lost = true
          raise IOError, "The participant reply was lost after commit"
        end
      end
      if fail_readback
        allow(@participant).to receive(:guard_change).and_wrap_original do |guard, change, scope|
          raise IOError, "The participant evidence could not be read" if lost
          guard.call(change, scope)
        end
      end
    end
    @task = @agent.invoke_async("Review a shipment", config: {phronomy_execution_participant: @participant})
  end

  def saved = stores.agent.executions.load(@participant.execution_id)

  def result_of(task = @task) = task.wait_result(timeout: 8)

  def expect_local_failure(code)
    expect { result_of }.to raise_error(Phronomy::ConfigurationError, /Approval/) do |error|
      expect(error.code).to eq(code)
    end
    expect(saved.status).to eq(:failed)
    expect(stores.agent.contents.fetch_json(saved.error_ref).fetch("code")).to eq(code)
    expect(saved.approval_request).to be_nil
    expect(@events).to be_empty
    expect(@projection_calls).to eq(1)
    expect(@provider_calls).to eq(1)
    expect(@tool_arguments).to be_empty
    expect(@participant.commits[:terminal]).to eq(1)
  end

  it "publishes the prepared display and keeps the original authorized Tool arguments" do
    start(display: "east")
    request = @events.pop(timeout: 8)
    expect(request.to_h.fetch(:id)).to eq(saved.approval_request.fetch("id"))
    expect(request.items.first.facts).to eq(saved.approval_request.fetch("items").first.fetch("facts"))
    expect(@participant.approvals).to eq([:ready, :ready])
    @agent.tool_approval_policy { :allow }
    result_of(@agent.approve_async(request.execution_id, approval_request_id: request.id, approved: true))
    expect(result_of).to include(output: "review recorded")
    expect(@projection_calls).to eq(1)
    expect(@provider_calls).to eq(2)
    expect(@tool_arguments).to eq(["warehouse-a"])
  end

  it "commits a known invalid display through the participant's finishing branch" do
    start(display: :duplicate)
    expect_local_failure("agent.approval_display_duplicate_key")
    expect(@participant.approvals).to eq([:invalid, :invalid])
    expect(stores.agent.retained_references(agent_id: @agent.agent_id).size).to eq(1)
  end

  it "records a display failure only when the participant explicitly finishes an unavailable approval" do
    start(display: :unavailable, decision: :fail)
    expect_local_failure("agent.approval_preparation_failed")
    expect(@participant.approvals).to eq([:unavailable, :unavailable])
    expect(stores.agent.contents.fetch_json(saved.error_ref).fetch("cause").fetch("message")).to eq(projection_error.message)
  end

  it "lets the participant save a wait without authorizing or publishing approval" do
    start(display: :unavailable, decision: :wait)
    expect { result_of }.to raise_error(projection_error)
    expect(@task.coordination_wait_execution_id).to eq(saved.execution_id)
    expect(saved.status).to eq(:active)
    expect(saved.approval_request).to be_nil
    expect(stores.agent.retained_references(agent_id: @agent.agent_id).size).to eq(1)
    expect(@events).to be_empty
    expect(@projection_calls).to eq(1)
    expect(@provider_calls).to eq(1)
    expect(@tool_arguments).to be_empty
  end

  it "preserves the original custody when no outcome is chosen for unavailable approval" do
    start(display: :unavailable)
    expect { result_of }.to raise_error(Phronomy::Agent::OutcomeRecoveryError) do |error|
      expect(error.cause).to equal(projection_error)
      expect(@agent.retry_outcome(recovery: error.recovery).outcome).to eq(:unavailable)
    end
    expect(saved.status).to eq(:active)
    expect(@events).to be_empty
    expect(@projection_calls).to eq(1)
    expect(@participant.commits[:terminal]).to eq(1)
  end

  it "rejects changed participant evidence before the original display projection runs" do
    start(display: "east", decision: :changed_evidence)
    expect { result_of }.to raise_error(Phronomy::Agent::OutcomeRecoveryError) do |error|
      expect(error.cause).to be_a(Phronomy::Persistence::StateConflictError)
    end
    expect(@projection_calls).to eq(0)
    expect(stores.agent.retained_references(agent_id: @agent.agent_id)).to be_empty
    expect(saved.status).to eq(:active)
  end

  it "retains an invalid late projection for a legacy participant after its original selection" do
    start(display: :duplicate, decision: :legacy_wait)
    expect { result_of }.to raise_error(Phronomy::Agent::OutcomeRecoveryError)
    expect(saved.status).to eq(:active)
    expect(@projection_calls).to eq(1)
    expect(@events).to be_empty
    expect(@participant.approvals).to be_empty
  end

  it "confirms a participant display failure after a lost reply without replaying its callback" do
    start(display: :unavailable, decision: :fail, lose_reply: true)
    expect_local_failure("agent.approval_preparation_failed")
    expect(stores.agent.retained_references(agent_id: @agent.agent_id).size).to eq(1)
  end

  it "confirms a participant wait after a lost reply without replaying its callback" do
    start(display: :unavailable, decision: :wait, lose_reply: true)
    expect { result_of }.to raise_error(projection_error)
    expect(@task.coordination_wait_execution_id).to eq(saved.execution_id)
    expect(saved.status).to eq(:active)
    expect(@participant.commits[:terminal]).to eq(1)
    expect(@projection_calls).to eq(1)
    expect(@tool_arguments).to be_empty
  end

  it "keeps custody when neither the participant reply nor its readback arrives" do
    start(display: :unavailable, decision: :fail, lose_reply: true, fail_readback: true)
    expect { result_of }.to raise_error(Phronomy::Agent::OutcomeRecoveryError) do |error|
      expect(@agent.reconcile_outcome(recovery: error.recovery).outcome).to eq(:unavailable)
    end
    expect(saved.status).to eq(:failed)
    expect(@participant.commits[:terminal]).to eq(1)
    expect(@projection_calls).to eq(1)
    expect(@events).to be_empty
  end
end
