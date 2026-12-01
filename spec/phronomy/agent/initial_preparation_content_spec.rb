# frozen_string_literal: true

require "spec_helper"
require "digest"

RSpec.describe "Agent activation with captured initial context content" do
  let(:stores) { Phronomy::PersistenceComposition.in_memory }
  let(:store) { stores.agent }
  let(:filtered_text) { "filtered shipping instruction" }
  let(:hook_content) { {"priority" => "expedited"} }
  let(:fault) { IOError.new("activation response interrupted") }
  let(:agent_class) do
    Class.new(Phronomy::Agent::Base) do
      agent_definition id: "initial-activation-content", version: 1
      model "offline"
    end
  end

  def content_ref(bytes) = "sha256:#{Digest::SHA256.hexdigest(bytes)}"

  def start(failure:)
    @calls = Hash.new(0)
    @callbacks_saw_durable_content = []
    policy = Class.new(Phronomy::Context::ContextPolicy) do
      define_method(:initialize) { |observe| @observe = observe }
      define_method(:call) do |input|
        @observe.call(:policy)
        Phronomy::Context::DefaultPolicy.instance.call(input)
      end
    end
    observe = lambda do |callback|
      @calls[callback] += 1
      @callbacks_saw_durable_content << [callback, store.contents.exist?(filtered_ref), store.contents.exist?(hook_ref)]
    end
    agent_class.context_policy(policy.new(observe))
    adapter = Phronomy::LLMAdapter::Base.new
    allow(adapter).to receive(:perform_complete) do |request, cancellation_token:|
      cancellation_token&.raise_if_cancelled!
      @calls[:provider] += 1
      @provider_input = request.message
      Phronomy::LLMAdapter::Response.new(content: "shipment reviewed", finish_reason: :stop)
    end
    Phronomy.configure { |config| config.llm_adapter = adapter }
    @agent = agent_class.create(persistence: store)
    allow(@agent).to receive(:run_input_filters!) do
      @calls[:filter] += 1
      filtered_text
    end
    @agent.before_llm_input = lambda do |_context|
      observe.call(:hook)
      Phronomy::Context::LLMInputPatch.new(segment_candidates: [{category: :knowledge, content: hook_content}])
    end
    intercept_activation(failure)
    @agent.invoke_async("review this shipment")
  end

  def intercept_activation(failure)
    allow_any_instance_of(Phronomy::Agent::InitialPreparation).to receive(:commit_captured_preparation).and_wrap_original do |commit, *arguments|
      Thread.current[:initial_content_activation] = true
      commit.call(*arguments)
    ensure
      Thread.current[:initial_content_activation] = nil
    end
    interrupt = true
    allow(store.coordinator).to receive(:atomic).and_wrap_original do |commit, *args, &work|
      next commit.call(*args, &work) unless Thread.current[:initial_content_activation] && interrupt
      interrupt = false
      if failure == :pre_commit
        commit.call(*args) do |scope|
          work.call(scope)
          raise fault
        end
      else
        commit.call(*args, &work)
        raise fault
      end
    end
  end

  def filtered_ref = content_ref(filtered_text)
  def hook_ref = content_ref(Phronomy::CanonicalJSON.dump(hook_content))
  def original_execution = store.executions.load(@recovery.execution_id)

  def require_recovery(task)
    expect { task.wait_result(timeout: 8) }.to raise_error(Phronomy::Agent::InitialPreparationRecoveryError) do |error|
      expect(error.cause).to equal(fault)
      @recovery = error.recovery
    end
    expect(@agent.pending_initial_preparation_recovery).to equal(@recovery)
    expect(@callbacks_saw_durable_content).to eq([[:hook, false, false], [:policy, false, false]])
    expect(@calls).to eq(filter: 1, hook: 1, policy: 1)
  end

  def expect_completed(receipt)
    expect(receipt).to be_resolved
    expect(receipt.continuation_state).to eq(:resumed)
    result = receipt.execution_task.wait_result(timeout: 8)
    expect(result).to include(execution_id: @recovery.execution_id, status: :completed, output: "shipment reviewed")
    expect(@agent.pending_initial_preparation_recovery).to be_nil
    expect(@calls).to eq(filter: 1, hook: 1, policy: 1, provider: 1)
    expect(@provider_input).to eq(filtered_text)
    expect(store.contents.fetch_text(filtered_ref)).to eq(filtered_text)
    expect(store.contents.fetch_json(hook_ref)).to eq(hook_content)
  end

  it "confirms the committed input and hook content before releasing Provider dispatch" do
    require_recovery(start(failure: :post_commit))
    expect(original_execution.status).to eq(:active)
    expect(original_execution.metadata["current_input_ref"]).to eq(filtered_ref)
    expect_completed(@agent.reconcile_initial_preparation(recovery: @recovery))
  end

  it "retries the same captured bytes after rollback without repeating the filter, hook, or Policy" do
    require_recovery(start(failure: :pre_commit))
    expect(original_execution.status).to eq(:preparing)
    expect(store.contents.exist?(filtered_ref)).to be(false)
    expect(store.contents.exist?(hook_ref)).to be(false)
    receipt = @agent.reconcile_initial_preparation(recovery: @recovery)
    expect(receipt.outcome).to eq(:confirmed_pre)
    expect(receipt).not_to be_resolved
    expect(@calls).to eq(filter: 1, hook: 1, policy: 1)
    expect_completed(@agent.retry_initial_preparation(recovery: @recovery))
  end

  it "retains activation if its filtered input cannot be verified and later confirms the original save" do
    require_recovery(start(failure: :post_commit))
    original = @agent.pending_initial_preparation_recovery
    verified_reference = filtered_ref
    recoverable_read = false
    allow_any_instance_of(Phronomy::Persistence::ContentRepository).to receive(:fetch).and_wrap_original do |read, ref|
      raise IOError, "filtered input read was interrupted" if ref == verified_reference && !recoverable_read
      read.call(ref)
    end
    blocked = @agent.reconcile_initial_preparation(recovery: original)
    expect(blocked).not_to be_resolved
    expect(blocked.outcome).to eq(:unavailable)
    expect(@agent.pending_initial_preparation_recovery).to equal(original)
    expect(@calls).to eq(filter: 1, hook: 1, policy: 1)
    recoverable_read = true
    expect_completed(@agent.reconcile_initial_preparation(recovery: original))
  end

  it "keeps the original admission when hook content differs from the captured bytes" do
    require_recovery(start(failure: :post_commit))
    corrupted_reference = hook_ref
    allow_any_instance_of(Phronomy::Persistence::ContentRepository).to receive(:fetch).and_wrap_original do |read, ref|
      (ref == corrupted_reference) ? '{"priority":"normal"}' : read.call(ref)
    end
    blocked = @agent.reconcile_initial_preparation(recovery: @recovery)
    expect(blocked).not_to be_resolved
    expect(blocked.outcome).to eq(:unavailable)
    expect(@agent.pending_initial_preparation_recovery).to equal(@recovery)
    expect(@calls).to eq(filter: 1, hook: 1, policy: 1)
  end
end
