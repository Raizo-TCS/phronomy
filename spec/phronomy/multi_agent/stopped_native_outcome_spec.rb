# frozen_string_literal: true

require "spec_helper"
require "timeout"
require_relative "../../integration/support/hosted_subagent"

RSpec.describe "Stopped native Agent outcome custody" do
  include_context "a native child requiring approval"

  let(:parent_class) do
    worker, protected_tool = child_class, approval_tool
    Class.new(Phronomy::MultiAgent::Orchestrator) do
      agent_definition id: "stopped-native-outcome-parent", version: 1
      model IntegrationFactors::LM_MODEL_30
      provider :openai
      tools protected_tool => nil
      subagent :worker, worker
    end
  end

  before do
    RubyLLM.configure do |configuration|
      configuration.openai_protocol = :chat_completions
      configuration.openai_api_key = "test"
    end
    @runtime = Phronomy::Runtime.instance
  end

  def lose_parent_save(rollback: false, peer: nil, responses: [dispatch, "child completed", "parent completed"])
    @provider = LLMStub.activate(responses: responses)
    @decision_count = 0
    native = Phronomy::MultiAgent::DurableSubagentCoordinator
    interrupted = [root_id, peer].compact
    lost = {}
    allow_any_instance_of(native).to receive(:commit_prepared_outcome).and_wrap_original do |commit, change|
      unless interrupted.include?(change.execution_id)
        next commit.call(change)
      end
      @decision_count += 1
      Thread.current[:stopped_native_rollback] = rollback && change.execution_id == root_id
      commit.call(change)
      lost[change.execution_id] = true
      raise IOError, "native terminal save reply interrupted"
    ensure
      Thread.current[:stopped_native_rollback] = false if interrupted.include?(change.execution_id)
    end
    allow(stores.agent.coordinator).to receive(:atomic).and_wrap_original do |commit, *arguments, &work|
      if Thread.current[:stopped_native_rollback]
        commit.call(*arguments) do |scope|
          work.call(scope)
          raise IOError, "native terminal save rolled back"
        end
      else
        commit.call(*arguments, &work)
      end
    end
    allow_any_instance_of(native).to receive(:guard_change).and_wrap_original do |guard, change, scope|
      raise IOError, "native terminal immediate readback interrupted" if lost[change.execution_id]

      guard.call(change, scope)
    end
  end

  def start_uncertain
    reservation = Phronomy::Agent::ReservedExecution.new(agent_id: parent.agent_id, execution_id: root_id)
    @original = parent.start_hosted(reservation: reservation, input: "shipment report")
    expect { @original.wait_result(timeout: 8) }.to raise_error(Phronomy::Agent::OutcomeRecoveryError) do |error|
      @original_error = error
    end
    @recovery = @original_error.recovery
    expect(parent.pending_outcome_recovery(execution_id: root_id)).to eq(@recovery)
  end

  def stop_runtime
    shutdown = @runtime.shutdown(timeout: 0.02, cancel_grace: 0.2)
    loop_instance = @runtime.__event_loop_if_initialized
    Timeout.timeout(4) { Thread.pass until !loop_instance.thread_alive? && @runtime.__stopped_workers_quiescent? }
    shutdown
  end

  def child_slot
    extension = stores.agent.executions.load(root_id).metadata.fetch("execution_extension")
    stores.multi_agent.contents.fetch_json(extension.fetch("state_ref")).fetch("children").fetch(0)
  end

  it "transfers the exact committed native result once and allows deferred Runtime cleanup" do
    lose_parent_save
    start_uncertain
    saved = stores.agent.executions.load(root_id)
    expect(saved.status).to eq(:completed)
    child = child_slot
    before = [parent.agent_id, child.fetch("agent_id")].to_h do |id|
      [id, stores.agent.retained_references(agent_id: id)]
    end
    recipient = @recovery.new_stopped_recipient
    rival = @recovery.new_stopped_recipient
    expect { recipient.reconcile }.to raise_error(Phronomy::RuntimeShutdownError, /workers must have stopped/)
    initial = stop_runtime
    expect(initial.cleanup_complete?).to be(false)
    expect(@runtime.reconcile_shutdown.blockers).to include(:receiver_custody_unverified)
    receipt = recipient.reconcile
    expect(receipt.outcome).to eq(:confirmed_post)
    expect(receipt.recovery_id).to eq(@recovery.recovery_id)
    expect(receipt.revision).to eq(saved.execution_revision)
    expect(receipt.value).to have_attributes(agent_id: parent.agent_id, execution_id: root_id, result: "parent completed")
    expect(recipient.reconcile).to equal(receipt)
    expect { rival.reconcile }.to raise_error(Phronomy::Error, /different recipient/)
    observed = parent.reconcile_outcome(recovery: @recovery)
    expect(observed).to have_attributes(ownership_state: :transferred, application_state: :pending, saved_outcome: :terminal)
    expect(observed.execution).to equal(receipt.value)
    expect(parent.pending_outcome_recovery(execution_id: root_id)).to be_nil
    before.each { |id, holds| expect(stores.agent.retained_references(agent_id: id)).to eq(holds) }
    report = @runtime.reconcile_shutdown
    expect(report.original_shutdown).to equal(initial)
    expect(report.blockers).to be_empty
    expect(report.cleanup_complete?).to be(true)
    expect(initial.cleanup_complete?).to be(false)
    expect(@runtime.reconcile_shutdown.cleanup_complete?).to be(true)
    expect(@provider.calls.length).to eq(3)
    expect(@decision_count).to eq(1)
    expect { @original.wait_result(timeout: 8) }.to raise_error { |error| expect(error).to equal(@original_error) }
  end

  it "preserves a rolled-back native terminal proposal and prohibits stopped writes" do
    lose_parent_save(rollback: true)
    start_uncertain
    original = stores.agent.executions.load(root_id).to_h
    expect(original.fetch("status")).to eq(:active)
    stop_runtime
    recipient = @recovery.new_stopped_recipient
    expect { recipient.retry_save }.to raise_error(Phronomy::Error, /read-only/)
    expect { recipient.reconcile }.to raise_error(Phronomy::Error, /post-state is unconfirmed/)
    expect(stores.agent.executions.load(root_id).to_h).to eq(original)
    expect(parent.pending_outcome_recovery(execution_id: root_id)).to equal(@recovery)
    expect(@runtime.reconcile_shutdown.cleanup_complete?).to be(false)
    expect(@provider.calls.length).to eq(3)
    expect(@decision_count).to eq(1)
  end

  it "retains the source when a child's retention differs from its captured authority" do
    lose_parent_save
    start_uncertain
    child = child_slot
    id = child.fetch("agent_id")
    hold = stores.agent.retained_references(agent_id: id).find { |candidate| candidate.owner_key == "subagent:#{root_id}" }
    expect(hold).not_to be_nil
    stop_runtime
    stores.agent.coordinator.atomic { |scope| stores.agent.release_retention(agent_id: id, owner_key: hold.owner_key, scope: scope) }
    recipient = @recovery.new_stopped_recipient
    expect { recipient.reconcile }.to raise_error(Phronomy::Persistence::StateConflictError, /child authority/)
    expect(parent.pending_outcome_recovery(execution_id: root_id)).to equal(@recovery)
    expect(@runtime.reconcile_shutdown.cleanup_complete?).to be(false)
    stores.agent.retain(hold)
    expect(recipient.reconcile.outcome).to eq(:confirmed_post)
  end

  it "keeps a saved native approval wait outside the terminal transfer" do
    lose_parent_save(responses: [protected_call])
    start_uncertain
    expect(stores.agent.executions.load(root_id).status).to eq(:suspended)
    stop_runtime
    recipient = @recovery.new_stopped_recipient
    expect { recipient.reconcile }.to raise_error(Phronomy::Error, /complete terminal evidence/)
    expect(parent.pending_outcome_recovery(execution_id: root_id)).to equal(@recovery)
    expect(@runtime.reconcile_shutdown.cleanup_complete?).to be(false)
    expect(events).to be_empty
    expect(@provider.calls.length).to eq(1)
  end

  it "withholds default Runtime replacement until every retained owner has transferred" do
    peer_id = SecureRandom.uuid
    lose_parent_save(peer: peer_id, responses: [dispatch, "child completed", "parent completed",
      dispatch, "peer child completed", "peer completed"])
    start_uncertain
    peer = parent_class.create(**options)
    reservation = Phronomy::Agent::ReservedExecution.new(agent_id: peer.agent_id, execution_id: peer_id)
    handle = peer.start_hosted(reservation: reservation, input: "peer shipment report")
    peer_recovery = nil
    expect { handle.wait_result(timeout: 8) }.to raise_error(Phronomy::Agent::OutcomeRecoveryError) do |error|
      peer_recovery = error.recovery
    end

    initial = stop_runtime
    expect(@recovery.new_stopped_recipient.reconcile.value.result).to eq("parent completed")
    expect(@runtime.reconcile_shutdown.blockers).to include(:receiver_custody_unverified)
    expect(peer.pending_outcome_recovery(execution_id: peer_id)).to equal(peer_recovery)
    expect { Phronomy::Runtime.reset_default!(timeout: 0) }.to raise_error(Phronomy::RuntimeShutdownError)
    expect(Phronomy::Runtime.instance).to equal(@runtime)

    expect(peer_recovery.new_stopped_recipient.reconcile.value.result).to eq("peer completed")
    expect(@runtime.reconcile_shutdown.cleanup_complete?).to be(true)
    expect(Phronomy::Runtime.reset_default!(timeout: 0)).to equal(initial)
    expect(Phronomy::Runtime.instance).not_to equal(@runtime)
    expect(@provider.calls.length).to eq(6)
    expect(@decision_count).to eq(2)
  end
end
