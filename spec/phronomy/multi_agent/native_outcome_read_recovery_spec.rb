# frozen_string_literal: true

require "spec_helper"
require_relative "../../integration/support/hosted_subagent"

RSpec.describe "Native terminal planning after a failed guarded read" do
  include_context "a native child requiring approval"

  before do
    RubyLLM.configure do |configuration|
      configuration.openai_protocol = :chat_completions
      configuration.openai_api_key = "test"
    end
    @counts = Hash.new(0)
    @fault = IOError.new("Native terminal read is unavailable")
    @previous = []
    parent.add_output_filter(lambda do |output|
      @counts[:filter] += 1
      output
    end)
    native = Phronomy::MultiAgent::DurableSubagentCoordinator
    allow_any_instance_of(native).to receive(:commit_prepared_outcome).and_wrap_original do |work, change|
      if change.execution_id == root_id
        @counts[:commit] += 1
        Thread.current[:root_read_subject] = true
      end
      work.call(change)
    ensure
      Thread.current[:root_read_subject] = nil
    end
    allow_any_instance_of(native).to receive(:terminal_outcome_plan).and_wrap_original do |work, subject, *rest|
      @counts[:decisions] += 1 if subject.execution_id == root_id
      work.call(subject, *rest)
    end
    @provider = LLMStub.activate(responses: [dispatch, "child completed", "parent completed"])
  end

  after { Phronomy::Runtime.instance.shutdown(timeout: 0.03, cancel_grace: 0.2) }

  def fail_initial_read(boundary)
    case boundary
    when :extension
      allow(stores.multi_agent.contents).to receive(:fetch).and_wrap_original do |work, ref|
        if Thread.current[:root_read_subject] && @previous.empty?
          @previous << ref
          raise @fault
        end
        work.call(ref)
      end
    when :child
      allow(stores.agent).to receive(:observe_execution).and_wrap_original do |work, **options|
        if Thread.current[:root_read_subject] && options.fetch(:execution_id) != root_id && @previous.empty?
          @previous << options.fetch(:scope)
          raise @fault
        end
        work.call(**options)
      end
    end
  end

  def start_retained_parent
    reservation = Phronomy::Agent::ReservedExecution.new(agent_id: parent.agent_id, execution_id: root_id)
    @task = parent.start_hosted(reservation: reservation, input: "one report")
    expect { @task.wait_result(timeout: 8) }.to raise_error(Phronomy::Agent::OutcomeRecoveryError) do |error|
      @error = error
      expect(error.cause).to equal(@fault)
    end
    @recovery = @error.recovery
    expect(parent.pending_outcome_recovery(execution_id: root_id)).to equal(@recovery)
    expect(@provider.calls.length).to eq(3)
    expect(@counts).to eq(filter: 1, commit: 1)
    expect(parent.retry_outcome_submission(recovery: @recovery).outcome).to eq(:unavailable)
  end

  %i[extension child].each do |boundary|
    it "reads a fresh guarded snapshot after a failed #{boundary} read, then finishes the original run once" do
      fail_initial_read(boundary)
      start_retained_parent
      saved = stores.agent.executions.load(root_id)
      expect(saved.status).to eq(:active)
      original_holds = stores.agent.retained_references(agent_id: parent.agent_id)
      before = parent.reconcile_outcome(recovery: @recovery)
      expect(before.outcome).to eq(:confirmed_pre), before.error&.cause&.full_message
      expect(before.ownership_state).to eq(:retained)
      expect(before.saved_outcome).to be_nil
      expect(@counts).to eq(filter: 1, commit: 1)
      expect(stores.agent.executions.load(root_id).to_h).to eq(saved.to_h)
      expect(stores.agent.retained_references(agent_id: parent.agent_id)).to eq(original_holds)
      receipt = parent.retry_outcome(recovery: @recovery)
      expect(receipt.outcome).to eq(:confirmed_post), receipt.error&.cause&.full_message
      expect(receipt.ownership_state).to eq(:released)
      expect(receipt.execution.result).to eq("parent completed")
      expect(stores.agent.executions.load(root_id).status).to eq(:completed)
      expect(@counts).to eq(filter: 1, commit: 1, decisions: 1)
      expect(@provider.calls.length).to eq(3)
      expect { @task.wait_result(timeout: 8) }.to raise_error { |error| expect(error).to equal(@error) }
    end
  end

  it "requires an explicit retry to invoke even the first application output conversion" do
    conversions = []
    output = Object.new
    output.define_singleton_method(:to_s) do
      conversions << :first
      "converted once"
    end
    parent.add_output_filter(->(_text) { output })
    fail_initial_read(:child)
    start_retained_parent
    2.times do
      result = parent.reconcile_outcome(recovery: @recovery)
      expect(result.outcome).to eq(:confirmed_pre)
      expect(result.saved_outcome).to be_nil
      expect(result.ownership_state).to eq(:retained)
      expect(stores.agent.executions.load(root_id).status).to eq(:active)
      expect(conversions).to be_empty
      expect(@counts).to eq(filter: 1, commit: 1)
    end
    result = parent.retry_outcome(recovery: @recovery)
    expect(result.outcome).to eq(:confirmed_post)
    expect(result.execution.result).to eq("converted once")
    expect(conversions).to eq([:first])
    expect(@counts).to eq(filter: 1, commit: 1, decisions: 1)
  end

  it "does not introspect a dynamic text converter while pinning plain bytes or observing" do
    effects = []
    type = Class.new(String) do
      undef_method :to_s
      define_method(:respond_to_missing?) do |name, include_private = false|
        effects << :lookup if name == :to_s
        name == :to_s || super(name, include_private)
      end
      define_method(:method_missing) do |name, *arguments|
        if name == :to_s
          effects << :conversion
          "dynamic text"
        else
          super(name, *arguments)
        end
      end
    end
    output = type.new("original")
    parent.add_output_filter(->(_text) { output })
    fail_initial_read(:child)
    start_retained_parent
    expect(effects).to be_empty
    expect(parent.reconcile_outcome(recovery: @recovery).outcome).to eq(:confirmed_pre)
    expect(effects).to be_empty
    receipt = parent.retry_outcome(recovery: @recovery)
    expect(receipt.execution.result).to eq("dynamic text")
    expect(effects).to eq([:conversion])
  end

  it "preserves the validated plain text if its application mutates it after a failed read" do
    text = +"admitted text"
    parent.add_output_filter(->(_output) { text })
    fail_initial_read(:extension)
    start_retained_parent
    text.replace("a later application value")
    before = parent.reconcile_outcome(recovery: @recovery)
    expect(before.outcome).to eq(:confirmed_pre)
    expect(before.saved_outcome).to be_nil
    receipt = parent.retry_outcome(recovery: @recovery)
    expect(receipt.execution.result).to eq("admitted text")
    expect(text).to eq("a later application value")
    expect(@provider.calls.size).to eq(3)
  end

  it "retains a cancellation requested between the failed read and the first decision" do
    fail_initial_read(:extension)
    start_retained_parent
    expect(stores.agent.request_cancellation(agent_id: parent.agent_id, execution_id: root_id)).to be(true)
    expect(parent.reconcile_outcome(recovery: @recovery).outcome).to eq(:confirmed_pre)
    receipt = parent.retry_outcome(recovery: @recovery)
    expect(receipt.outcome).to eq(:confirmed_post)
    expect(receipt.execution.cancellation_requested).to be(true)
    expect(receipt.execution.result).to eq("parent completed")
    expect(@counts).to eq(filter: 1, commit: 1, decisions: 1)
  end

  %i[parent child].each do |owner|
    it "requires the original #{owner} hold before any first output conversion" do
      conversions = []
      output = Object.new
      output.define_singleton_method(:to_s) do
        conversions << :first
        "report"
      end
      parent.add_output_filter(->(_text) { output })
      fail_initial_read(:child)
      start_retained_parent
      extension = stores.agent.executions.load(root_id).metadata.fetch("execution_extension")
      slot = stores.multi_agent.contents.fetch_json(extension.fetch("state_ref")).fetch("children").fetch(0)
      id = (owner == :parent) ? parent.agent_id : slot.fetch("agent_id")
      hold = stores.agent.retained_references(agent_id: id).find { |entry| entry.owner_key == "subagent:#{root_id}" }
      expect(hold).not_to be_nil
      stores.agent.coordinator.atomic { |scope| stores.agent.release_retention(agent_id: id, owner_key: hold.owner_key, scope: scope) }

      %i[reconcile_outcome retry_outcome].each do |action|
        receipt = parent.public_send(action, recovery: @recovery)
        expect(receipt.outcome).to eq(:unavailable)
        expect(receipt.error.cause).to be_a(Phronomy::Persistence::StateConflictError)
        expect(receipt.ownership_state).to eq(:retained)
        expect(stores.agent.executions.load(root_id).status).to eq(:active)
        expect(stores.agent.retained_references(agent_id: id)).not_to include(hold)
        expect(conversions).to be_empty
        expect(@counts).to eq(filter: 1, commit: 1)
      end
      stores.agent.retain(hold)
      receipt = parent.retry_outcome(recovery: @recovery)
      expect(receipt.outcome).to eq(:confirmed_post), receipt.error&.cause&.full_message
      expect(conversions).to eq([:first])
      expect(@counts).to eq(filter: 1, commit: 1, decisions: 1)
    end
  end

  it "requires the admitted parent revision before the first native decision" do
    fail_initial_read(:child)
    start_retained_parent
    prior = stores.agent.executions.load(root_id)
    stores.agent.executions.save(root_id, expected_revision: prior.execution_revision,
      execution: prior.with(metadata: prior.metadata.merge("newer_owner" => true)))
    snapshot = stores.agent.executions.load(root_id).to_h
    %i[reconcile_outcome retry_outcome].each do |action|
      result = parent.public_send(action, recovery: @recovery)
      expect(result.outcome).to eq(:unavailable)
      expect(result.error.cause).to be_a(Phronomy::Persistence::StateConflictError)
      expect(result.ownership_state).to eq(:retained)
      expect(stores.agent.executions.load(root_id).to_h).to eq(snapshot)
    end
    expect(@counts).to eq(filter: 1, commit: 1)
    expect(@provider.calls.length).to eq(3)
  end

  it "discards failed observations, keeps custody, and can explicitly retry when the child is readable" do
    fail_initial_read(:child)
    start_retained_parent
    reads = []
    faults = 2
    allow(stores.agent).to receive(:observe_execution).and_wrap_original do |work, **options|
      if options.fetch(:execution_id) != root_id && faults.positive?
        reads << options.fetch(:scope)
        faults -= 1
        raise @fault
      end
      work.call(**options)
    end
    %i[retry_outcome reconcile_outcome].each do |action|
      observation = parent.public_send(action, recovery: @recovery)
      expect(observation.error.cause).to equal(@fault)
      expect(observation.ownership_state).to eq(:retained)
      expect(observation.outcome).to eq(:unavailable)
    end
    expect((@previous + reads).map(&:object_id).uniq.length).to eq(3)
    expect(@counts).to eq(filter: 1, commit: 1)
    expect(stores.agent.executions.load(root_id).status).to eq(:active)
    expect(parent.retry_outcome(recovery: @recovery).outcome).to eq(:confirmed_post)
    expect(@counts).to eq(filter: 1, commit: 1, decisions: 1)
    expect(@provider.calls.length).to eq(3)
  end
end
