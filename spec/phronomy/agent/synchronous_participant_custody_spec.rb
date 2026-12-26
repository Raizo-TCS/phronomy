# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Synchronous participant custody before a live session" do
  class SessionlessParticipant
    attr_reader :binding, :calls, :execution_id

    def initialize(mode)
      @mode = mode
      @binding = Phronomy::Agent::ExecutionExtensionState.new(binding_key: "sessionless-contract", binding_version: 1)
      @calls = 0
    end

    def commit(change)
      @execution_id = change.execution_id
      @calls += 1
      change.coordinator.atomic do |scope|
        change.prepare_in(scope)
        change.commit_in(scope)
        if @mode == :pre
          @read_failure = true
          raise IOError, "terminal proposal rolled back"
        end
      end
      if @mode == :post
        @read_failure = true
        raise IOError, "terminal response lost"
      end
    end

    def guard_change(_change, _scope)
      return unless @read_failure
      @read_failure = false
      raise IOError, "immediate participant proof unavailable"
    end

    def change_evidence(_change, _scope)
      {"binding" => binding.binding_key}
    end
  end

  before do
    @runtime = Phronomy::Runtime.instance
    @stores = Phronomy::PersistenceComposition.in_memory
    @events = []
    type = Class.new(Phronomy::Agent::Base) do
      agent_definition id: "sessionless-participant", version: 1
    end
    @agent = type.create(persistence: @stores.agent, on_event: ->(event) { @events << event })
    @environment = @agent.__execution_environment
    @control_receiver = @environment.receiver
    @registry = @control_receiver.registry
    @setup_error = ArgumentError.new("session installation refused")
    allow(@environment).to receive(:build_agent_session).and_raise(@setup_error)
  end

  after { @runtime.shutdown(timeout: 0.03, cancel_grace: 0.2) }

  def result_of(task) = task.wait_result(timeout: 5)

  def on_owner(&action)
    result = Phronomy::AsyncResult.deferred
    receiver = Object.new
    receiver.define_singleton_method(:deliver_on_event_loop) do |_message|
      result.complete(action.call)
    rescue => error
      result.fail(error)
    end
    @control_receiver.post(Struct.new(:coordinator).new(receiver), completion: result)
    result_of(result)
  end

  def start(mode)
    @participant = SessionlessParticipant.new(mode)
    @original = @agent.invoke_async("prepare once", config: {phronomy_execution_participant: @participant})
  end

  def expect_retained(error)
    id = @participant.execution_id
    expect(error).to be_a(Phronomy::Agent::OutcomeRecoveryError)
    expect(@agent.pending_outcome_recovery(execution_id: id)).to equal(error.recovery)
    expect(@agent.pending_initial_preparation_recovery).to be_nil
    state, admitted, owned, sessionless = on_owner do
      owner = @registry.terminal_operation(id)
      [@registry.agent_execution_state(id), @registry.agent_execution_admitted?(@agent.agent_id),
        @registry.owns_terminal_operation?(owner), !owner.command.state_required]
    end
    expect(state).to be_nil
    expect([admitted, owned, sessionless]).to eq([true, true, true])
    expect(@participant.calls).to eq(1)
    error.recovery
  end

  it "uses the accepted invocation participant and releases after confirmed setup failure" do
    start(:none)
    expect { result_of(@original) }.to raise_error { |error| expect(error).to equal(@setup_error) }
    expect(@participant.calls).to eq(1)
    expect(@stores.agent.result(@participant.execution_id)).to include(status: :failed)
    expect(@registry.agent_execution_admitted?(@agent.agent_id)).to be(false)
    expect(@agent.pending_initial_preparation_recovery).to be_nil
    expect(@agent.unload!).to be(true)
  end

  %i[pre post].each do |mode|
    it "retains the original token after #{mode} uncertainty without a synthetic session" do
      start(mode)
      closed_error = nil
      expect { result_of(@original) }.to raise_error(Phronomy::Agent::OutcomeRecoveryError) { |error| closed_error = error }
      recovery = expect_retained(closed_error)
      saved = @stores.agent.result(@participant.execution_id)
      expect(saved[:status]).to eq((mode == :pre) ? :active : :failed)
      %i[reconcile_outcome retry_outcome].each do |action|
        receipt = @agent.public_send(action, recovery: recovery)
        expect(receipt.outcome).to eq(:unavailable)
        expect(receipt.application_state).to eq(:pending)
        expect(receipt.ownership_state).to eq(:retained)
        expect(receipt.execution).to be_nil
        expect(receipt.error.cause.message).to include("no supported retained outcome proof")
      end
      expect(@stores.agent.result(@participant.execution_id)).to eq(saved)
      expect(@participant.calls).to eq(1)
      expect { result_of(@original) }.to raise_error { |error| expect(error).to equal(closed_error) }
      expect(@events.none? { |event| %i[done error cancelled handoff].include?(event.type) }).to be(true)
    end
  end

  it "first-executes a positively refused terminal worker through the existing submission retry" do
    terminal_submitting = false
    allow(@environment).to receive(:build_agent_session) do
      terminal_submitting = true
      raise @setup_error
    end
    refused = false
    allow(Phronomy::Execution).to receive(:submit_with_rejection_evidence).and_wrap_original do |original, *args, **options, &work|
      if terminal_submitting && !refused
        refused = true
        error = Phronomy::BackpressureError.new("terminal worker refused")
        options.fetch(:on_rejected).call(error)
        raise error
      end
      original.call(*args, **options, &work)
    end
    start(:none)
    closed_error = nil
    expect { result_of(@original) }.to raise_error(Phronomy::Agent::OutcomeRecoveryError) { |error| closed_error = error }
    id = closed_error.execution_id
    expect(@participant.calls).to eq(0)
    expect(@agent.pending_outcome_recovery(execution_id: id)).to equal(closed_error.recovery)
    expect(@agent.pending_initial_preparation_recovery).to be_nil
    receipt = @agent.retry_outcome_submission(recovery: closed_error.recovery)
    expect(receipt).to have_attributes(outcome: :confirmed_post, application_state: :applied, ownership_state: :released)
    expect(receipt.execution.status).to eq(:failed)
    expect(receipt.execution.error.fetch("message")).to eq("session installation refused")
    expect(@participant.calls).to eq(1)
    expect(@registry.agent_execution_admitted?(@agent.agent_id)).to be(false)
    expect { result_of(@original) }.to raise_error { |error| expect(error).to equal(closed_error) }
    expect(@agent.unload!).to be(true)
  end

  it "applies a late confirmed sessionless result through a fresh observer without replaying the old listener" do
    reject_ready = true
    allow(@control_receiver).to receive(:post).and_wrap_original do |original, message, **options|
      if reject_ready && message.is_a?(Phronomy::Agent::OutcomeRecoveryOperation::Ready)
        false
      else
        original.call(message, **options)
      end
    end
    start(:none)
    closed_error = nil
    expect { result_of(@original) }.to raise_error(Phronomy::Agent::OutcomeRecoveryError) { |error| closed_error = error }
    recovery = expect_retained(closed_error)
    reject_ready = false
    receipt = @agent.reconcile_outcome(recovery: recovery)
    expect(receipt).to have_attributes(outcome: :confirmed_post, application_state: :applied, ownership_state: :released)
    expect(receipt.execution).to eq(@stores.agent.observe_execution(agent_id: @agent.agent_id, execution_id: @participant.execution_id))
    expect(@participant.calls).to eq(1)
    expect(@registry.agent_execution_admitted?(@agent.agent_id)).to be(false)
    expect(@events.none? { |event| %i[done error cancelled handoff].include?(event.type) }).to be(true)
    expect { result_of(@original) }.to raise_error { |error| expect(error).to equal(closed_error) }
    expect(@agent.unload!).to be(true)
  end

  it "finishes a partial sessionless application without duplicating the captured journal" do
    failure_pending = true
    allow(@agent).to receive(:__replace_root).and_wrap_original do |original, root|
      if failure_pending && @participant&.calls&.positive?
        failure_pending = false
        raise IOError, "live root replacement failed after journal application"
      end
      original.call(root)
    end
    start(:none)
    closed_error = nil
    expect { result_of(@original) }.to raise_error(Phronomy::Agent::OutcomeRecoveryError) { |error| closed_error = error }
    recovery = expect_retained(closed_error)
    partial_journal = on_owner { @agent.send(:_journal_records_snapshot) }
    expect(partial_journal).not_to be_empty
    receipt = @agent.reconcile_outcome(recovery: recovery)
    expect(receipt).to have_attributes(outcome: :confirmed_post, application_state: :applied, ownership_state: :released)
    expect(on_owner { @agent.send(:_journal_records_snapshot) }).to eq(partial_journal)
    expect(@participant.calls).to eq(1)
    expect(@registry.agent_execution_admitted?(@agent.agent_id)).to be(false)
    expect(@events.none? { |event| %i[done error cancelled handoff].include?(event.type) }).to be(true)
    expect { result_of(@original) }.to raise_error { |error| expect(error).to equal(closed_error) }
    expect(@agent.unload!).to be(true)
  end

  %i[root journal].each do |changed|
    it "retains sessionless custody when the live #{changed} no longer matches either captured state" do
      reject_ready = true
      allow(@control_receiver).to receive(:post).and_wrap_original do |original, message, **options|
        (reject_ready && message.is_a?(Phronomy::Agent::OutcomeRecoveryOperation::Ready)) ? false : original.call(message, **options)
      end
      start(:none)
      closed_error = nil
      expect { result_of(@original) }.to raise_error(Phronomy::Agent::OutcomeRecoveryError) { |error| closed_error = error }
      recovery = expect_retained(closed_error)
      on_owner do
        if changed == :root
          root = @agent.send(:__root_for_operation)
          @agent.__replace_root(root.with(agent_revision: root.agent_revision + 10))
        else
          @agent.send(:_append_journal_records, [:unrelated_record])
        end
      end
      reject_ready = false
      receipt = @agent.reconcile_outcome(recovery: recovery)
      expect(receipt).to have_attributes(outcome: :confirmed_post, application_state: :pending, ownership_state: :retained)
      expect(receipt.error.cause).to be_a(Phronomy::Persistence::StateConflictError)
      expect(receipt.error.cause.message).to include("root or journal changed")
      expect_retained(closed_error)
      expect(@participant.calls).to eq(1)
    end
  end
end
