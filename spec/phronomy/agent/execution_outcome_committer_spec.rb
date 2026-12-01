# frozen_string_literal: true

require "spec_helper"

RSpec.describe Phronomy::Agent::ExecutionOutcomeCommitter do
  let(:stores) { Phronomy::PersistenceComposition.in_memory }
  let(:persistence) { stores.agent }
  let(:wiring) { {} }
  let(:agent_class) do
    Class.new(Phronomy::Agent::Base) do
      agent_definition id: "outcome-contract", version: 1
    end
  end
  let(:agent) { agent_class.create(agent_id: "outcome-agent", persistence: persistence) }
  let(:worker) { described_class.new(agent: agent, persistence: persistence) }
  let(:metadata) { {} }
  let(:execution) do
    input = Phronomy::Agent::JournalRecord.new(agent_id: agent.agent_id,
      execution_id: "outcome-execution", kind: :external_message, channel: :llm, role: :user,
      content_ref: persistence.contents.put_text("input"),
      context_generation: agent.agent_root.transcript_generation, context_candidate: true)
    Phronomy::Agent::AgentExecution.start(agent_root: agent.agent_root,
      input_record: input, execution_id: "outcome-execution", metadata: metadata)
      .with(status: :active, phase: :calling_llm)
  end
  let(:view) do
    described_class::TerminalView.new(phase: :completed, output: "answer", usage: {input_tokens: 3},
      approval_request: nil, rejected: false, input_blocked: false, output_blocked: false,
      block_error: nil, invocation_error: nil, handoff: nil, callback_failure: nil,
      source_error: nil, cancel_requested: false)
  end

  let(:approval_request) do
    item = Phronomy::Agent::ToolApprovalRequest::Item.new(tool_invocation_id: "child-1",
      tool_call_id: "call-1", tool_name: "lookup", arguments: {}, facts: {},
      reason: "approval required", origin: :local, metadata: {})
    Phronomy::Agent::ToolApprovalRequest.new(execution_id: execution.execution_id, items: [item])
  end

  def command(**changes)
    described_class::Command.new(execution_id: execution.execution_id, fsm_session_id: "session-1",
      expected_execution_revision: execution.execution_revision, root: agent.agent_root,
      journal_records: [].freeze, execution: execution,
      runtime_snapshot: {llm_results: [].freeze, runtime_events: [].freeze, active_call: nil}.freeze,
      terminal_view: view, state_required: true, wiring: wiring, **changes)
  end

  def lose_atomic_response(coordinator, skip: 0, &after_commit)
    armed = true
    allow(coordinator).to receive(:atomic).and_wrap_original do |original, &write|
      result = original.call(&write)
      if armed
        if skip > 0
          skip -= 1
        else
          armed = false
          after_commit&.call
          raise IOError, "response lost after commit"
        end
      end
      result
    end
  end

  def lose_response(&after_commit)
    lose_atomic_response(persistence.coordinator, &after_commit)
  end

  before do
    persistence.transaction { |tx| tx.executions.create_active(execution) }
  end

  after { Phronomy.reset_runtime! }

  [false, true].each do |rejected|
    it "atomically saves completed output with rejected=#{rejected} without changing live state" do
      operation = command(terminal_view: view.with(rejected: rejected))
      result = worker.commit_outcome(operation)
      saved = persistence.executions.load(execution.execution_id)
      expect(saved.to_h).to eq(result.execution.to_h)
      expect(saved.status).to eq(rejected ? :rejected : :completed)
      expect(saved.execution_revision).to eq(execution.execution_revision + 1)
      expect(result.root.agent_revision).to eq(operation.root.agent_revision + 1)
      expect(result.root.context_revision).to eq(operation.root.context_revision + 1)
      expect(result.root.journal_position).to eq(operation.root.journal_position + 3)
      expect(result.appended_records.map(&:kind)).to eq([:external_message, :final_output,
        rejected ? :execution_rejected : :execution_completed])
      expect(result.result[:output]).to eq("answer")
      expect(result.result[:rejected]).to eq(rejected ? true : nil)
      expect(result.result[:usage]).to eq(view.usage)
      expect(result.result.fetch(:messages).map(&:content)).to eq(["input"])
      expect(agent.agent_root).to equal(operation.root)
      expect(operation.execution).to equal(execution)
    end
  end

  [nil, 0].each do |input_count|
    it "stores admitted provider usage without reacquiring input count #{input_count.inspect}" do
      reads = 0
      usage_class = Class.new(Phronomy::LLMAdapter::TokenUsage) do
        define_method(:input) do
          reads += 1
          raise "Provider input usage was already read" if reads > 1
          super()
        end

        def to_h = raise("Provider subclass must not control persistence encoding")
      end
      response = Phronomy::LLMAdapter::Response.new(content: "answer", finish_reason: :stop,
        usage: usage_class.new(input: input_count))
      expect(reads).to eq(1)
      call = {llm_call_id: "call-1", response: response, started_at: Time.now.utc.iso8601(6),
              manifest_ref: persistence.contents.put_json({})}
      operation = command(runtime_snapshot: {llm_results: [call], runtime_events: []})
      result = worker.commit_outcome(operation)

      expect(result.type).to eq(:completed)
      expect(reads).to eq(1)
      reference = persistence.executions.load(execution.execution_id).llm_calls.fetch(0).usage_ref
      if input_count.nil?
        expect(reference).to be_nil
      else
        expect(persistence.contents.fetch_json(reference)).to eq("input" => 0, "output" => nil, "cached" => nil, "cache_creation" => nil)
      end
    end
  end

  {Phronomy::Error => :failed, Phronomy::CancellationError => :cancelled,
   Phronomy::FilterBlockError => :blocked, Phronomy::TimeoutError => :failed}.each do |error_class, status|
    it "saves #{error_class} as #{status} with audit-only records" do
      error = error_class.new("execution failed")
      operation = command(terminal_view: view.with(source_error: error))
      result = worker.commit_outcome(operation)
      expect(result.type).to eq(:failed)
      expect(result.error).to equal(error)
      expect(result.execution.status).to eq(status)
      expect(result.root.context_revision).to eq(operation.root.context_revision)
      expect(result.appended_records.none?(&:context_candidate)).to be(true)
      expect(result.appended_records.last.kind).to eq(:"execution_#{status}")
      expect(persistence.contents.fetch_json(result.execution.error_ref)).to eq(
        "class" => error_class.name, "message" => error.message
      )
    end
  end

  it "retains approval records in nonterminal working state without advancing Journal or Context" do
    request = approval_request
    operation = command(terminal_view: view.with(phase: :suspended, approval_request: request))
    result = worker.commit_outcome(operation)
    expect(result.type).to eq(:suspended)
    expect(result.execution).not_to be_terminal
    expect(result.execution.phase).to eq(:approval)
    expect(result.execution.working_records.map(&:kind)).to eq(%i[external_message approval_required])
    expect(result.root.lifecycle_status).to eq(:suspended)
    expect(result.root.context_revision).to eq(operation.root.context_revision)
    expect(result.root.journal_position).to eq(operation.root.journal_position)
    expect(result.approval_request).to equal(request)
    expect(result.appended_records).to be_empty
  end

  it "uses one approval request projection for both the journal entry and the suspended execution" do
    projections = 0
    request_class = Class.new(Phronomy::Agent::ToolApprovalRequest) do
      define_method(:to_h) do
        projections += 1
        super().merge(items: items.map { |item| item.to_h.merge(reason: "review #{projections}") })
      end
    end
    request = request_class.new(execution_id: execution.execution_id, items: approval_request.items)
    result = worker.commit_outcome(command(terminal_view: view.with(phase: :suspended, approval_request: request)))
    saved = persistence.executions.load(execution.execution_id)
    record = saved.working_records.find { |entry| entry.kind == :approval_required }
    encoded = persistence.contents.fetch_json(record.content_ref)

    expect(encoded.fetch("id")).to eq(request.id)
    expect(encoded.fetch("items").first.fetch("reason")).to eq("review 1")
    expect(saved.approval_request).to eq(encoded)
    expect(projections).to eq(1)
    expect(result.approval_request).to equal(request)
  end

  [nil, Phronomy::CancellationError.new("cancelled")].each do |error|
    it "reuses a committed #{error ? "failed" : "completed"} result after F1 response loss without another write" do
      operation = command(terminal_view: view.with(source_error: error))
      lose_response
      result = worker.commit_outcome(operation)
      expect(result.type).to eq(error ? :failed : :completed)
      expect(result.execution.execution_revision).to eq(execution.execution_revision + 1)
      expect(persistence.coordinator).to have_received(:atomic).at_least(:once)
      expect(result.root.to_h).to eq(persistence.agents.load(agent.agent_id).to_h)
      expect(result.error).to equal(error) if error
      expect(result.result[:output]).to eq("answer") unless error
    end
  end

  it "recovers a suspended change by proving its entire saved state (F1)" do
    request = approval_request
    operation = command(terminal_view: view.with(phase: :suspended, approval_request: request))
    lose_response
    expect(worker.commit_outcome(operation).type).to eq(:suspended)
    expect(persistence.coordinator).to have_received(:atomic).at_least(:once)
    expect(persistence.executions.load(execution.execution_id).status).to eq(:suspended)
  end

  it "rolls back a transcript failure and does not attempt a second terminal transition" do
    operation = command
    allow(Phronomy::Agent::RuntimeInput).to receive(:new).and_wrap_original do |original, **args|
      reader = original.call(**args)
      allow(reader).to receive(:materialize_journal_records).and_raise(IOError, "transcript unavailable")
      reader
    end
    allow(persistence.coordinator).to receive(:atomic).and_call_original
    expect { worker.commit_outcome(operation) }.to raise_error(IOError, /transcript unavailable/)
    expect(persistence.coordinator).to have_received(:atomic).at_least(:once)
    expect(persistence.executions.load(execution.execution_id).to_h).to eq(execution.to_h)
    expect(persistence.agents.load(agent.agent_id).to_h).to eq(operation.root.to_h)
    expect(persistence.journals.read(agent.agent_id, after: 0)).to be_empty
  end

  it "rolls back Execution and Journal if Root CAS loses (F2/G5/G8)" do
    operation = command
    concurrent = operation.root.with(agent_revision: operation.root.agent_revision + 1)
    persistence.agents.save(agent.agent_id, expected_revision: operation.root.agent_revision, root: concurrent)
    expect { worker.commit_outcome(operation) }.to raise_error(Phronomy::Persistence::ConflictError)
    expect(persistence.executions.load(execution.execution_id).to_h).to eq(execution.to_h)
    expect(persistence.journals.read(agent.agent_id, after: 0)).to be_empty
    expect(persistence.agents.load(agent.agent_id).to_h).to eq(concurrent.to_h)
  end

  it "leaves an uncertain result recoverable when the full readback fails" do
    operation = command
    lose_response do
      allow_any_instance_of(Phronomy::Agent::Persistence::ExecutionRepository).to receive(:load).and_raise(IOError, "readback unavailable")
    end
    expect { worker.commit_outcome(operation) }.to raise_error(Phronomy::ExecutionRehydrationRequiredError, /readback unavailable/)
  end

  [:execution, :root, :journal].each do |mismatch|
    it "rejects changed #{mismatch} contents after F1 even with the same revision" do
      operation = command
      lose_response do
        case mismatch
        when :execution
          allow_any_instance_of(Phronomy::Agent::Persistence::ExecutionRepository).to receive(:load).and_wrap_original do |original, id|
            value = original.call(id)
            value.with(execution_revision: value.execution_revision, metadata: {"changed" => true})
          end
        when :root
          allow_any_instance_of(Phronomy::Agent::Persistence::AgentRepository).to receive(:load).and_wrap_original do |original, id|
            value = original.call(id)
            value.with(agent_revision: value.agent_revision, context_revision: value.context_revision + 1)
          end
        when :journal
          allow_any_instance_of(Phronomy::Agent::Persistence::JournalRepository).to receive(:read).and_return([])
        end
      end
      expect { worker.commit_outcome(operation) }.to raise_error(Phronomy::ExecutionRehydrationRequiredError)
    end
  end

  it "rejects reuse of an old command instead of accepting a matching terminal identity" do
    operation = command
    committed = worker.commit_outcome(operation)
    expect { worker.commit_outcome(operation.with(terminal_view: view.with(rejected: true))) }
      .to raise_error(Phronomy::Persistence::ConflictError)
    expect(persistence.executions.load(execution.execution_id).to_h).to eq(committed.execution.to_h)
  end

  context "owned child coordination" do
    let(:child_state) { "active" }
    let(:binding) { Phronomy::Agent::ExecutionExtensionState.new(binding_key: "test.participant", binding_version: 1) }
    let(:metadata) { {"execution_extension" => binding.to_h} }
    let(:wiring) do
      participant = double(binding: binding, guard_change: nil, change_evidence: child_state)
      allow(participant).to receive(:commit) do |change|
        stores.coordinator.atomic do |scope|
          change.prepare_in(scope)
          change.commit_in(scope, pending: child_state == "active" && change.cancel_requested)
        end
      end
      {phronomy_execution_participant: participant}
    end

    it "captures a generic participant's encoded observation without granting replay proof" do
      output = +"original encoded output"
      observations, outcomes, proofs = [], [], []
      result = worker.commit_outcome(command(terminal_view: view.with(output: output)),
        on_outcome: ->(value) { outcomes << value }, on_observation: ->(value, **) { observations << value },
        on_evidence: ->(value) { proofs << value })
      output.replace("changed after save")
      expect(result.type).to eq(:completed)
      expect(outcomes).to eq([result])
      expect(observations.fetch(0).result).to eq("original encoded output")
      expect(observations.fetch(0)).to eq(persistence.observe_execution(agent_id: agent.agent_id, execution_id: execution.execution_id))
      expect(proofs).to be_empty
    end

    it "retains proposed output while a rollback remains an unconfirmed failure" do
      observations, outcomes, proofs = [], [], []
      allow(stores.coordinator).to receive(:atomic).and_wrap_original do |original, &work|
        original.call do |scope|
          work.call(scope)
          raise IOError, "participant transaction rolled back"
        end
      end
      expect do
        worker.commit_outcome(command, on_outcome: ->(value) { outcomes << value },
          on_observation: ->(value, **) { observations << value }, on_evidence: ->(value) { proofs << value })
      end.to raise_error(Phronomy::ExecutionRehydrationRequiredError)
      expect(outcomes.fetch(0).type).to eq(:completed)
      expect(observations.fetch(0).result).to eq("answer")
      expect(persistence.executions.load(execution.execution_id).status).to eq(:active)
      expect(proofs).to be_empty
    end

    it "retains an active child and cancellation intent in a nonterminal wait" do
      operation = command(terminal_view: view.with(cancel_requested: true))
      result = worker.commit_outcome(operation)
      expect(result.type).to eq(:coordination_wait)
      expect(result.execution.status).to eq(:active)
      expect(result.execution.metadata["cancellation_requested"]).to be(true)
      expect(result.error).to be_a(Phronomy::ExecutionRehydrationRequiredError)
      expect(result.root).to equal(operation.root)
      expect(result.appended_records).to be_empty
    end

    [false, true].each do |response_lost|
      it "preserves cancellation recorded after command capture, response_lost=#{response_lost}" do
        operation = command
        expect(operation.terminal_view.cancel_requested).to be(false)
        persistence.request_cancellation(agent_id: agent.agent_id, execution_id: execution.execution_id)
        expect(persistence.executions.load(execution.execution_id).execution_revision).to eq(operation.expected_execution_revision)
        lose_response if response_lost
        result = worker.commit_outcome(operation)
        expect(result.type).to eq(:coordination_wait)
        expect(result.execution.metadata["cancellation_requested"]).to be(true)
        expect(result.execution).to be_active
        expect(result.execution.to_h).to eq(persistence.executions.load(execution.execution_id).to_h)
        expect(operation.terminal_view.cancel_requested).to be(false)
        expect(result.appended_records).to be_empty
      end
    end

    it "adopts exactly the saved waiting record after response loss (F1)" do
      operation = command(terminal_view: view.with(cancel_requested: true))
      lose_response
      result = worker.commit_outcome(operation)
      expect(result.type).to eq(:coordination_wait)
      expect(result.execution.to_h).to eq(persistence.executions.load(execution.execution_id).to_h)
      expect(persistence.coordinator).to have_received(:atomic).at_least(:once)
    end

    it "rejects a different waiting payload even at the expected revision (F1)" do
      operation = command(terminal_view: view.with(cancel_requested: true))
      lose_response do
        allow_any_instance_of(Phronomy::Agent::Persistence::ExecutionRepository).to receive(:load).and_wrap_original do |original, id|
          saved = original.call(id)
          saved.with(metadata: saved.metadata.merge("different" => true), execution_revision: saved.execution_revision)
        end
      end
      expect { worker.commit_outcome(operation) }.to raise_error(Phronomy::ExecutionRehydrationRequiredError)
    end

    context "a cancelled reservation" do
      let(:child_state) { "reserved" }

      it "does not wait for an unstarted cancelled child" do
        operation = command(terminal_view: view.with(cancel_requested: true,
          source_error: Phronomy::CancellationError.new("cancelled")))
        expect(worker.commit_outcome(operation).execution.status).to eq(:cancelled)
      end
    end
  end

  context "Handoff persistence" do
    let(:wiring) do
      {phronomy_execution_participant: Phronomy::MultiAgent::HandoffParticipant.new(persistence: stores.multi_agent,
        main_agent_id: agent.agent_id, expected_revision: 1)}
    end
    let(:target) { agent_class.create(agent_id: "handoff-target", persistence: persistence) }
    let(:routing) do
      Phronomy::MultiAgent::HandoffState.new(main_agent_id: agent.agent_id, handoff_revision: 1,
        active_agent_id: agent.agent_id, active_handoff_context_ref: nil, phase: "stable",
        pending_source_execution_id: nil, pending_target_execution_id: nil,
        created_at: Time.now.utc.iso8601(6), updated_at: Time.now.utc.iso8601(6), metadata: {})
    end
    let(:manifest) do
      Phronomy::Context::LLMInputManifest.new(call_sequence: 1, call_mode: :complete, segments: [],
        model_config_ref: persistence.contents.put_json({}), assembly_policy_version: 7)
    end
    let(:metadata) do
      {"manifest_ref" => persistence.contents.put_json(manifest.to_h),
       "reservation" => {"kind" => "handoff", "main_agent_id" => agent.agent_id},
       "execution_extension" => wiring.fetch(:phronomy_execution_participant).binding.to_h}
    end
    let(:request) do
      Phronomy::Agent::ControlRequest.new(target_agent_id: target.agent_id, responsibility: "Continue",
        selection: {current_request: true, history: true, knowledge: false, tool_exchanges: true}, llm_call_id: "call-1", tool_call_id: "tool-1")
    end
    let(:view) { super().with(handoff: request) }

    before { stores.multi_agent.handoff_states.save(agent.agent_id, expected_revision: nil, state: routing) }

    it "atomically transfers routing, Context and Source to one deterministic Target ID" do
      operation = command
      result = worker.commit_outcome(operation)
      transfer = stores.multi_agent.handoff_states.load(agent.agent_id)
      target_id = "handoff-target-#{Digest::SHA256.hexdigest([execution.execution_id, target.agent_id].join("\0"))}"
      expect(result.type).to eq(:handed_off)
      expect(result.execution.status).to eq(:handed_off)
      expect(result.execution.metadata.fetch("transfer_receipt")["target_execution_id"]).to eq(target_id)
      expect(transfer.pending_target_execution_id).to eq(target_id)
      expect(transfer.phase).to eq("target_pending")
      expect(transfer.active_agent_id).to eq(target.agent_id)
      expect(transfer.metadata["target_definition"]).to eq("id" => "outcome-contract", "version" => 1)
      expect(result.appended_records.map(&:kind)).to eq(%i[external_message execution_handed_off])
      expect(result.root.context_revision).to eq(operation.root.context_revision + 1)
      expect(persistence.contents.fetch_json(transfer.active_handoff_context_ref)["responsibility"]).to eq("Continue")
      expect { persistence.executions.load(target_id) }.to raise_error(Phronomy::Persistence::NotFoundError)
      expect(agent.agent_root).to equal(operation.root)
    end

    it "captures the actual Source transfer receipt independently of retained replay" do
      observation, proof = nil, nil
      result = worker.commit_outcome(command,
        on_observation: ->(value, **) { observation = value }, on_evidence: ->(value) { proof = value })
      expect(result.type).to eq(:handed_off)
      expect(observation.status).to eq(:handed_off)
      expect(observation.transfer_receipt).to eq(result.execution.metadata.fetch("transfer_receipt"))
      expect(observation).to eq(persistence.observe_execution(agent_id: agent.agent_id, execution_id: execution.execution_id))
      expect(proof).to be_nil
    end

    it "reuses Source transfer after F1 without rebuilding Context or advancing routing twice" do
      operation = command
      lose_response
      allow(Phronomy::Agent::TransferProjection).to receive(:new).and_call_original
      result = worker.commit_outcome(operation)
      expect(result.type).to eq(:handed_off)
      expect(Phronomy::Agent::TransferProjection).to have_received(:new).once
      expect(persistence.coordinator).to have_received(:atomic).at_least(:once)
      expect(stores.multi_agent.handoff_states.load(agent.agent_id).handoff_revision).to eq(2)
    end

    it "rolls back transfer and Source when the Root save fails" do
      operation = command
      allow_any_instance_of(Phronomy::Agent::Persistence::AgentRepository).to receive(:save).and_raise(Phronomy::Persistence::ConflictError, "Root conflict")
      expect { worker.commit_outcome(operation) }.to raise_error(Phronomy::Persistence::ConflictError)
      expect(stores.multi_agent.handoff_states.load(agent.agent_id).to_h).to eq(routing.to_h)
      expect(persistence.executions.load(execution.execution_id).to_h).to eq(execution.to_h)
      expect(persistence.journals.read(agent.agent_id, after: 0)).to be_empty
    end

    {
      content: [Phronomy::Persistence::ContentRepository, :put_json],
      retention: [Phronomy::Agent::Persistence::RetentionRepository, :retain],
      routing: [Phronomy::MultiAgent::Persistence::HandoffStateRepository, :save],
      journal: [Phronomy::Agent::Persistence::JournalRepository, :append],
      execution: [Phronomy::Agent::Persistence::ExecutionRepository, :save]
    }.each do |point, (repository, method)|
      it "rolls Source, routing and holds back after the #{point} write fails" do
        operation = command
        allow_any_instance_of(repository).to receive(method).and_wrap_original do |original, *args, **kwargs|
          original.call(*args, **kwargs)
          raise IOError, "injected after #{point}"
        end
        expect { worker.commit_outcome(operation) }.to raise_error(IOError, /injected/)
        expect(stores.multi_agent.handoff_states.load(agent.agent_id).to_h).to eq(routing.to_h)
        expect(persistence.executions.load(execution.execution_id).to_h).to eq(execution.to_h)
        expect(persistence.journals.read(agent.agent_id, after: 0)).to be_empty
        expect(persistence.retained_references(agent_id: agent.agent_id)).to be_empty
        expect(persistence.retained_references(agent_id: target.agent_id)).to be_empty
      end
    end

    [:owner, :revision, :cancelled].each do |conflict|
      it "rejects #{conflict} routing before transferring Source" do
        operation = command
        newer = case conflict
        when :owner then routing.with(active_agent_id: target.agent_id)
        when :cancelled then routing.with(metadata: {"cancelled_execution_ids" => [execution.execution_id]})
        else routing.with
        end
        stores.multi_agent.handoff_states.save(agent.agent_id, expected_revision: 1, state: newer)
        error_class = (conflict == :cancelled) ? Phronomy::CancellationError : Phronomy::Persistence::ConflictError
        expect { worker.commit_outcome(operation) }.to raise_error(error_class)
        expect(stores.multi_agent.handoff_states.load(agent.agent_id).to_h).to eq(newer.to_h)
        expect(persistence.executions.load(execution.execution_id).to_h).to eq(execution.to_h)
      end
    end

    [nil, Phronomy::Error.new("Target failed")].each do |error|
      it "stabilizes Target routing in the same #{error ? "failure" : "completion"} transaction" do
        operation = command(terminal_view: view.with(handoff: nil, source_error: error))
        pending = routing.with(phase: "target_active", pending_target_execution_id: execution.execution_id)
        stores.multi_agent.handoff_states.save(agent.agent_id, expected_revision: 1, state: pending)
        result = worker.commit_outcome(operation)
        expect(result.type).to eq(error ? :failed : :completed)
        expect(stores.multi_agent.handoff_states.load(agent.agent_id).phase).to eq("stable")
      end
    end

    it "does not acquire ordinary child-wait selection for a Handoff recovery error" do
      operation = command
      operation = operation.with(terminal_view: view.with(source_error: Phronomy::ExecutionRehydrationRequiredError.new("recover")))
      expect { worker.commit_outcome(operation) }.to raise_error(Phronomy::ExecutionRehydrationRequiredError)
    end

    it "preserves callback precedence over Source error, suspension and Handoff" do
      failure = Phronomy::StreamCallbackError.new(event_type: :text_delta, original_error: RuntimeError.new("callback"))
      callback = double(to_stream_callback_error: failure)
      operation = command(terminal_view: view.with(callback_failure: callback, phase: :suspended,
        source_error: Phronomy::ExecutionRehydrationRequiredError.new("recover")))
      expect(worker.commit_outcome(operation).error).to equal(failure)
      expect(stores.multi_agent.handoff_states.load(agent.agent_id).to_h).to eq(routing.to_h)
    end
  end

  it "exposes one internal command including current participant wiring" do
    expect(described_class::Command.members).to include(:wiring, :execution, :terminal_view)
    expect(Phronomy::Agent.const_defined?(:HandoffOutcomeCommitter, false)).to be(false)
  end
end
