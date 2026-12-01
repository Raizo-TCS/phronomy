# frozen_string_literal: true

require "spec_helper"
require "digest"
require_relative "../../integration/support/hosted_subagent"

RSpec.describe "Native parent terminal-result custody policy acceptance" do
  include_context "a native child requiring approval"
  let(:effects) { [] }
  let(:child_tool) do
    results = effects
    behavior = -> { @baseline_behavior&.call }
    Class.new(Phronomy::Tool::Base) do
      tool_name "child_recovery_action"
      description "Records the one child action"
      param :input, type: :string, desc: "Action input"
      on_error :raise
      define_method(:execute) do |input:|
        results << input
        behavior.call
        "child action completed"
      end
    end
  end
  let(:child_class) { IntegrationFactors.agent_class("base", tools: [child_tool]) }

  let(:parent_class) do
    worker, selected_policy = child_class, policy
    Class.new(Phronomy::MultiAgent::Orchestrator) do
      agent_definition id: "parent-result-policy-#{selected_policy}", version: 1
      model IntegrationFactors::LM_MODEL_30
      provider :openai
      tools IntegrationFactors::NoApprovalTool => nil
      subagent :worker, worker, on_error: selected_policy
    end
  end

  before do
    RubyLLM.configure do |configuration|
      configuration.openai_protocol = :chat_completions
      configuration.openai_api_key = "test"
    end
    responses = [dispatch, LLMStub.tool_call_response("child_recovery_action", {input: "once"})]
    responses << "child completed" if ending == :success
    responses << "parent completed"
    @recorder = LLMStub.activate(responses: responses)
    @runtime = Phronomy::Runtime.instance
    allow_any_instance_of(child_class).to receive(:start_reserved_async).and_wrap_original do |original, **options|
      @child_agent_id = original.receiver.agent_id
      @child_execution_id = options.fetch(:reservation).execution_id
      original.call(**options).tap { |task| @original_child_task ||= task }
    end
  end

  after { @runtime.shutdown(timeout: 0.03, cancel_grace: 0.2) }

  def result_of(task) = task.wait_result(timeout: 8)

  [:raise, :skip].each do |selected_policy|
    [:success, :failure, :cancellation].each do |selected_ending|
      context "with #{selected_policy} policy and child #{selected_ending}" do
        let(:policy) { selected_policy }
        let(:ending) { selected_ending }
        it "preserves business semantics and records exact custody and release evidence" do
          @baseline_behavior = if ending == :failure
            -> { raise IOError, "ordinary child action failed" }
          elsif ending == :cancellation
            -> {
              stores.agent.request_cancellation(agent_id: @child_agent_id, execution_id: @child_execution_id)
              raise Phronomy::CancellationError, "ordinary child action cancelled"
            }
          end
          reservation = Phronomy::Agent::ReservedExecution.new(agent_id: parent.agent_id, execution_id: root_id)
          original = parent.start_hosted(reservation: reservation, input: "run", config: {cancellation_token: token})
          expected_failure = ending == :cancellation || (ending == :failure && policy == :raise)
          parent_error = nil
          if expected_failure
            expect { result_of(original) }.to raise_error(Phronomy::Error) { |error| parent_error = error }
            expect(parent_error).not_to be_a(Phronomy::TimeoutError)
            expect(parent_error).not_to be_a(Phronomy::RuntimeShutdownError)
          else
            expect(result_of(original)).to include(output: "parent completed")
          end
          child = child_class.get(@child_agent_id)
          child_result = result_of(@original_child_task)
          expect(child_result.fetch(:status)).to eq({success: :completed, failure: :failed, cancellation: :cancelled}.fetch(ending))
          result = parent.resume(root_id)
          expect(result.fetch(:status)).to eq(expected_failure ? :failed : :completed)
          if expected_failure
            expected_message = (ending == :failure) ? "ordinary child action failed" : "ordinary child action cancelled"
            expect(parent_error.message).to include(expected_message)
            expect(result.fetch(:error).to_s).to include(expected_message)
          end
          extension = stores.agent.execution_extension(agent_id: parent.agent_id, execution_id: root_id,
            binding_key: "phronomy.subagent")
          children = stores.multi_agent.contents.fetch_json(extension.state_ref).fetch("children")
          expected_imported = !expected_failure
          expected_acknowledged = expected_failure
          expected_release = expected_imported || expected_acknowledged
          slot = children.fetch(0)
          expect(slot.fetch("imported")).to eq(expected_imported)
          if expected_acknowledged
            observed = stores.agent.observe_execution(agent_id: child.agent_id, execution_id: @child_execution_id)
            outcome = {"result" => observed.result, "raw_output" => observed.raw_output,
                       "error" => observed.error, "transfer_receipt" => observed.transfer_receipt}
            expect(slot.fetch("terminal_acknowledgement")).to eq(
              "version" => 1, "agent_id" => child.agent_id, "execution_id" => @child_execution_id,
              "reservation" => observed.reservation.correlation, "status" => observed.status.to_s,
              "outcome_digest" => Digest::SHA256.hexdigest(Phronomy::CanonicalJSON.dump(outcome))
            )
          else
            expect(slot).not_to have_key("terminal_acknowledgement")
          end
          registry = child.__execution_environment.registry
          expect(registry.agent_execution_admitted?(child.agent_id)).to be(false)
          expect(registry.agent_execution_admitted?(parent.agent_id)).to be(false)
          holds = [parent, child].to_h { |agent| [agent.agent_id, stores.agent.retained_references(agent_id: agent.agent_id).map(&:to_h)] }
          expect(holds.fetch(parent.agent_id)).to eq([Phronomy::Agent::Retention.new(agent_id: parent.agent_id,
            execution_id: root_id, owner_key: "subagent:#{root_id}").to_h])
          expect(holds.fetch(child.agent_id)).to eq([Phronomy::Agent::Retention.new(agent_id: child.agent_id,
            execution_id: @child_execution_id, owner_key: "subagent:#{root_id}").to_h])
          if expected_release
            expect(parent.unload_with_completed_child!(root_id, execution_id: @child_execution_id)).to be(true)
            expect(parent_class.get(parent.agent_id)).to be_nil
            expect(child_class.get(child.agent_id)).to be_nil
          else
            expect { parent.unload_with_completed_child!(root_id, execution_id: @child_execution_id) }
              .to raise_error(Phronomy::AgentBusyError, "No matching completed coordination history")
          end
          holds.each do |id, before|
            expect(stores.agent.retained_references(agent_id: id).map(&:to_h)).to eq(before)
          end
          expected_calls = if ending == :success
            4
          else
            expected_failure ? 2 : 3
          end
          expect(@recorder.calls.size).to eq(expected_calls)
          forget_imported = -> { stores.multi_agent.forget_subagents(agent_id: parent.agent_id, execution_id: root_id, require_import: true) }
          if expected_imported
            expect(forget_imported.call).to be(true)
          else
            expect(&forget_imported).to raise_error(Phronomy::AgentBusyError, /not been imported/)
            holds.each do |id, before|
              expect(stores.agent.retained_references(agent_id: id).map(&:to_h)).to eq(before)
            end
            expect(stores.multi_agent.forget_subagents(agent_id: parent.agent_id, execution_id: root_id)).to be(true)
          end
          expect(effects).to eq(["once"])
        end
      end
    end
  end
  context "while terminal data is visible before physical completion" do
    let(:policy) { :raise }
    let(:ending) { :success }

    it "keeps the imported child and both holds for either policy until the parent worker returns" do
      entered, release = Queue.new, Queue.new
      allow_any_instance_of(Phronomy::Agent::ExecutionOutcomeCommitter).to receive(:commit_outcome)
        .and_wrap_original do |original, operation, **options|
        outcome = original.call(operation, **options)
        if operation.execution.agent_id == parent.agent_id && operation.execution_id == root_id
          entered << true
          release.pop
        end
        outcome
      end
      reservation = Phronomy::Agent::ReservedExecution.new(agent_id: parent.agent_id, execution_id: root_id)
      task = parent.start_hosted(reservation: reservation, input: "run", config: {cancellation_token: token})
      Timeout.timeout(8) { entered.pop }
      expect(stores.agent.executions.load(root_id)).to be_terminal
      expect(parent.send(:__execution_custody_pending?, root_id)).to be(true)
      ext = stores.agent.execution_extension(agent_id: parent.agent_id, execution_id: root_id, binding_key: "phronomy.subagent")
      expect(stores.multi_agent.contents.fetch_json(ext.state_ref).fetch("children").first.fetch("imported")).to be(true)
      [true, false].each do |profile|
        expect { stores.multi_agent.forget_subagents(agent_id: parent.agent_id, execution_id: root_id, require_import: profile) }
          .to raise_error(Phronomy::AgentBusyError)
      end
      expect([parent.agent_id, @child_agent_id].map { |id| stores.agent.retained_references(agent_id: id).size }).to eq([1, 1])
      release << true
      expect(result_of(task)).to include(output: "parent completed")
      expect(stores.multi_agent.forget_subagents(agent_id: parent.agent_id, execution_id: root_id, require_import: true)).to be(true)
      expect(effects).to eq(["once"])
    ensure
      release << true
    end

    it "reserves unloaded identities through deletion and allows materialization afterwards" do
      reservation = Phronomy::Agent::ReservedExecution.new(agent_id: parent.agent_id, execution_id: root_id)
      expect(result_of(parent.start_hosted(reservation: reservation, input: "run", config: {cancellation_token: token})))
        .to include(output: "parent completed")
      parent_id = parent.agent_id
      expect(parent.unload_with_completed_child!(root_id, execution_id: @child_execution_id)).to be(true)
      entered, release = Queue.new, Queue.new
      allow(stores.agent).to receive(:remove_execution_extension).and_wrap_original do |original, **args|
        entered << true
        release.pop
        original.call(**args)
      end
      worker = Thread.new { stores.multi_agent.forget_subagents(agent_id: parent_id, execution_id: root_id, require_import: true) }
      Timeout.timeout(8) { entered.pop }
      expect { child_class.load(@child_agent_id, persistence: stores.agent) }.to raise_error(Phronomy::AgentBusyError)
      release << true
      expect(Timeout.timeout(8) { worker.value }).to be(true)
      expect(child_class.load(@child_agent_id, persistence: stores.agent).agent_id).to eq(@child_agent_id)
    ensure
      release << true if release
      worker&.join(8)
    end
  end

  context "when the parent terminal save loses its response" do
    let(:policy) { :raise }
    let(:ending) { :failure }

    def lose_parent_terminal_reply(mode:, unreadable: false)
      @parent_fault = {armed: true, readback: false, attempts: 0}
      allow_any_instance_of(Phronomy::Agent::ExecutionChange).to receive(:perform).and_wrap_original do |original|
        change = original.receiver
        selected = change.agent_id == parent.agent_id && change.execution_id == root_id && change.kind == :terminal
        Thread.current[:parent_terminal_acknowledgement_fault] = selected
        original.call
      ensure
        Thread.current[:parent_terminal_acknowledgement_fault] = nil
      end
      allow(stores.agent.coordinator).to receive(:atomic).and_wrap_original do |original, *args, &transaction|
        selected = Thread.current[:parent_terminal_acknowledgement_fault]
        if selected && @parent_fault[:readback]
          @parent_fault[:readback] = false
          raise IOError, "parent immediate readback unavailable"
        end
        next original.call(*args, &transaction) unless selected && @parent_fault[:armed]
        @parent_fault[:armed] = false
        @parent_fault[:attempts] += 1
        if mode == :pre
          original.call(*args) do |scope|
            transaction.call(scope)
            @parent_fault[:readback] = unreadable
            raise IOError, "parent terminal transaction rolled back and response lost"
          end
        else
          original.call(*args, &transaction)
          @parent_fault[:readback] = unreadable
          raise IOError, "parent terminal transaction committed and response lost"
        end
      end
    end

    [:pre, :post].product([false, true]).each do |mode, unreadable|
      it "keeps acknowledgement atomic for #{mode} loss with readback #{unreadable ? "unavailable" : "available"}" do
        @baseline_behavior = -> { raise IOError, "ordinary child action failed" }
        lose_parent_terminal_reply(mode: mode, unreadable: unreadable)
        reservation = Phronomy::Agent::ReservedExecution.new(agent_id: parent.agent_id, execution_id: root_id)
        original = parent.start_hosted(reservation: reservation, input: "run", config: {cancellation_token: token})
        error = nil
        expect { result_of(original) }.to raise_error { |failure| error = failure }
        expect(error).not_to be_a(Phronomy::TimeoutError)
        expect(@parent_fault[:attempts]).to eq(1)
        child = child_class.get(@child_agent_id)
        child_result = result_of(@original_child_task)
        expect(child_result.fetch(:status)).to eq(:failed)
        saved = stores.agent.executions.load(root_id)
        extension = stores.agent.execution_extension(agent_id: parent.agent_id, execution_id: root_id,
          binding_key: "phronomy.subagent")
        slot = stores.multi_agent.contents.fetch_json(extension.state_ref).fetch("children").first
        expect(slot.fetch("imported")).to be(false)
        expect(saved.terminal?).to eq(mode == :post)
        if mode == :post
          expect(slot.fetch("terminal_acknowledgement")).to include("execution_id" => @child_execution_id,
            "status" => "failed")
        else
          expect(slot).not_to have_key("terminal_acknowledgement")
        end
        retained = mode == :pre || unreadable
        if retained
          expect(error).to be_a(Phronomy::Agent::OutcomeRecoveryError)
          expect(error.cause).to be_a(unreadable ? Phronomy::ExecutionRehydrationRequiredError : IOError)
          recovery = error.recovery
          expect(parent.pending_outcome_recovery(execution_id: root_id)).to equal(recovery)
          expect(parent.pending_terminal_recovery(execution_id: root_id)).to be_nil
          expect(parent.__execution_environment.registry.agent_execution_admitted?(parent.agent_id)).to be(true)
          expect { parent.unload_with_completed_child!(root_id, execution_id: @child_execution_id) }
            .to raise_error(Phronomy::AgentBusyError)
          expect_live(parent)
          expect_live(child)
          receipt = parent.reconcile_outcome(recovery: recovery)
          if mode == :pre
            expect([receipt.outcome, receipt.application_state, receipt.ownership_state])
              .to eq([:confirmed_pre, :pending, :retained])
            expect(receipt.saved_outcome).to be_nil
            expect(stores.agent.executions.load(root_id).to_h).to eq(saved.to_h)
            expect { parent.unload_with_completed_child!(root_id, execution_id: @child_execution_id) }
              .to raise_error(Phronomy::AgentBusyError)
            receipt = parent.retry_outcome(recovery: recovery)
          end
          expect([receipt.outcome, receipt.application_state, receipt.ownership_state, receipt.saved_outcome])
            .to eq([:confirmed_post, :applied, :released, :terminal])
          expect(receipt.execution.status).to eq(:failed)
          expect(receipt.execution.error.fetch("message")).to include("ordinary child action failed")
          observed = stores.agent.observe_execution(agent_id: parent.agent_id, execution_id: root_id)
          expect(receipt.execution.to_h).to eq(observed.to_h)
          expect(parent.pending_outcome_recovery(execution_id: root_id)).to be_nil
          expect(parent.__execution_environment.registry.agent_execution_admitted?(parent.agent_id)).to be(false)
          expect(stores.agent.executions.load(root_id).to_h).to eq(saved.to_h) if mode == :post
        else
          # Immediate post readback preserves the ordinary business failure;
          # there is no retained save capability to reconcile in this case.
          expect(error).not_to be_a(Phronomy::Agent::OutcomeRecoveryError)
          expect(error.message).to include("ordinary child action failed")
          expect(parent.pending_outcome_recovery(execution_id: root_id)).to be_nil
        end
        final_extension = stores.agent.execution_extension(agent_id: parent.agent_id, execution_id: root_id,
          binding_key: "phronomy.subagent")
        final_slot = stores.multi_agent.contents.fetch_json(final_extension.state_ref).fetch("children").first
        child_observation = stores.agent.observe_execution(agent_id: child.agent_id, execution_id: @child_execution_id)
        child_outcome = {"result" => child_observation.result, "raw_output" => child_observation.raw_output,
                         "error" => child_observation.error, "transfer_receipt" => child_observation.transfer_receipt}
        expect(final_slot.fetch("imported")).to be(false)
        expect(final_slot.fetch("terminal_acknowledgement")).to eq(
          "version" => 1, "agent_id" => child.agent_id, "execution_id" => @child_execution_id,
          "reservation" => child_observation.reservation.correlation, "status" => "failed",
          "outcome_digest" => Digest::SHA256.hexdigest(Phronomy::CanonicalJSON.dump(child_outcome))
        )
        expect(stores.agent.executions.load(root_id).status).to eq(:failed)
        expect(parent.unload_with_completed_child!(root_id, execution_id: @child_execution_id)).to be(true)
        expect(parent_class.get(parent.agent_id)).to be_nil
        expect(child_class.get(child.agent_id)).to be_nil
        expect(stores.agent.retained_references(agent_id: parent.agent_id)).not_to be_empty
        expect(stores.agent.retained_references(agent_id: child.agent_id)).not_to be_empty
        expect(effects).to eq(["once"])
        expect(@recorder.calls.size).to eq(2)
        expect { result_of(original) }.to raise_error { |observed| expect(observed).to equal(error) }
        expect(parent.pending_terminal_recovery(execution_id: root_id)).to be_nil
      end
    end
  end
end
