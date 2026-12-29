# frozen_string_literal: true

require "spec_helper"

RSpec.describe Phronomy::Persistence do
  let(:stores) { Phronomy::PersistenceComposition.in_memory }
  subject(:persistence) { stores.agent }

  let(:root) do
    Phronomy::Agent::AgentRoot.create(
      agent_id: "agent-1",
      agent_definition_id: "test-agent",
      agent_definition_version: 1
    )
  end

  it "rolls back all logical stores as one transaction" do
    expect do
      persistence.transaction do |tx|
        tx.agents.create(root)
        tx.contents.put_text("temporary")
        raise "rollback"
      end
    end.to raise_error("rollback")

    expect { persistence.agents.load(root.agent_id) }
      .to raise_error(Phronomy::Persistence::NotFoundError)
    temporary_id = "sha256:#{Digest::SHA256.hexdigest("temporary")}"
    expect(persistence.contents.exist?(temporary_id)).to be(false)
  end

  it "stores structured durable state as DurableRecord rather than domain objects" do
    persistence.agents.create(root)

    stored = persistence.coordinator.backend.view.records("agent.roots").fetch(root.agent_id).record
    expect(stored).to be_a(Phronomy::Storage::DurableRecord)
    expect(stored.record_type).to eq("phronomy.agent_root")
    expect(stored.format_version).to eq("0.1")
    expect(stored.payload.fetch("agent_id")).to eq(root.agent_id)
    expect(stored).not_to be_a(Phronomy::Agent::AgentRoot)
    expect(persistence.coordinator.backend.view.records("agent.roots").fetch(root.agent_id).revision).to eq(0)
  end

  it "keeps raw Backend indexing independent from DurableRecord payload semantics" do
    raw_agents = persistence.coordinator.backend.view.records("agent.roots")
    opaque = Phronomy::Storage::DurableRecord.new(
      record_type: "opaque.backend-test",
      format_version: "0.1",
      payload: {"not_an_agent_schema" => true}
    )

    expect do
      raw_agents.insert(
        key: "opaque-agent",
        revision: 7, attributes: {},
        record: opaque
      )
    end.not_to raise_error

    expect(raw_agents.fetch("opaque-agent").record.payload)
      .to eq("not_an_agent_schema" => true)
    expect(raw_agents.fetch("opaque-agent").revision).to eq(7)
  end

  it "uses ExecutionRepository as atomic Agent admission without parsing status from payload" do
    persistence.transaction { |tx| tx.agents.create(root) }
    input_ref = persistence.contents.put_text("hello")
    input_record = Phronomy::Agent::JournalRecord.new(
      agent_id: root.agent_id,
      kind: :input_received,
      channel: :external,
      role: :user,
      content_ref: input_ref
    )
    first = Phronomy::Agent::AgentExecution.start(
      agent_root: root,
      input_record: input_record
    )
    second = Phronomy::Agent::AgentExecution.start(
      agent_root: root,
      input_record: input_record
    )

    persistence.transaction { |tx| tx.executions.create_active(first) }
    expect do
      persistence.transaction { |tx| tx.executions.create_active(second) }
    end.to raise_error(Phronomy::AgentBusyError)

    stored = persistence.coordinator.backend.view.records("agent.executions").fetch(first.execution_id).record
    metadata = persistence.coordinator.backend.view.records("agent.executions").fetch(first.execution_id).attributes
    expect(stored).to be_a(Phronomy::Storage::DurableRecord)
    expect(stored.record_type).to eq("phronomy.agent_execution")
    expect(metadata).to include(owner: root.agent_id, active: true)
  end

  describe "workflow_states" do
    it "creates and advances optimistic revisions" do
      revision = stores.workflow.save(
        "workflow-1",
        expected_revision: nil,
        snapshot: {fields: {count: 1}, phase: "pause"}
      )
      expect(revision).to eq(1)

      record = stores.workflow.load("workflow-1")
      expect(record[:revision]).to eq(1)
      expect(record[:snapshot]).to eq(
        "fields" => {"count" => 1},
        "phase" => "pause"
      )

      revision = stores.workflow.save(
        "workflow-1",
        expected_revision: 1,
        snapshot: {fields: {count: 2}, phase: "__end__"}
      )
      expect(revision).to eq(2)
      expect(stores.workflow.load("workflow-1")[:revision]).to eq(2)

      stored = persistence.coordinator.backend.view.records("workflow.states").fetch("workflow-1").record
      expect(stored).to be_a(Phronomy::Storage::DurableRecord)
      expect(persistence.coordinator.backend.view.records("workflow.states").fetch("workflow-1").revision).to eq(2)
    end

    it "rejects stale saves instead of overwriting a newer snapshot" do
      stores.workflow.save(
        "workflow-1",
        expected_revision: nil,
        snapshot: {fields: {count: 1}, phase: "pause"}
      )

      expect do
        stores.workflow.save(
          "workflow-1",
          expected_revision: nil,
          snapshot: {fields: {count: 99}, phase: "__end__"}
        )
      end.to raise_error(Phronomy::Persistence::ConflictError)

      expect(
        stores.workflow.load("workflow-1")[:snapshot]["fields"]["count"]
      ).to eq(1)
    end

    it "returns immutable copies so caller mutation cannot alter stored state" do
      stores.workflow.save(
        "workflow-1",
        expected_revision: nil,
        snapshot: {fields: {items: ["a"]}, phase: "pause"}
      )

      loaded = stores.workflow.load("workflow-1")
      expect do
        loaded[:snapshot]["fields"]["items"] << "caller-mutation"
      end.to raise_error(FrozenError)

      expect(
        stores.workflow.load("workflow-1")[:snapshot]["fields"]["items"]
      ).to eq(["a"])
    end

    it "rejects non-canonical Workflow values at the durable codec boundary" do
      callable = -> { :ok }

      expect do
        stores.workflow.save(
          "workflow-proc",
          expected_revision: nil,
          snapshot: {fields: {callable: callable}, phase: "pause"}
        )
      end.to raise_error(Phronomy::Persistence::SerializationError, /unsupported Workflow durable value/)
    end

    it "rolls Agent and Workflow durable state back in the same transaction" do
      expect do
        persistence.transaction do |tx|
          tx.agents.create(root)
          stores.workflow.save(
            "workflow-1",
            expected_revision: nil,
            snapshot: {fields: {count: 1}, phase: "pause"}
          )
          raise "rollback-all"
        end
      end.to raise_error("rollback-all")

      expect { persistence.agents.load(root.agent_id) }
        .to raise_error(Phronomy::Persistence::NotFoundError)
      expect(stores.workflow.load("workflow-1")).to be_nil
      expect(persistence.coordinator.backend.view.records("workflow.states").read("workflow-rollback")).to be_nil
    end
  end

  describe "durable owner guardrails" do
    ["agent revision", "journal position"].each_with_index do |label, index|
      it "preserves the #{label} conflict for an equivalent failed condition" do
        view = persistence.coordinator.backend.view
        allow(view).to receive(:check!) do |guards:, conditions:|
          failed = conditions.fetch(index)
          copy = failed.class.new(**failed.to_h)
          raise Phronomy::Storage::ConditionFailedError.new(copy)
        end

        expect {
          persistence.assert_agent_watermark!(agent_id: root.agent_id, agent_revision: 1, journal_position: 2)
        }.to raise_error(Phronomy::Persistence::ConflictError, "#{label} conflict") { |error|
          expect(error.cause).to be_instance_of(Phronomy::Storage::ConflictError)
          expect(error.cause.cause).to be_instance_of(Phronomy::Storage::ConditionFailedError)
        }
      end
    end

    it "checks Agent revision and Journal position without returning replacement state" do
      persistence.agents.create(root)
      expect(
        persistence.assert_agent_watermark!(
          agent_id: root.agent_id,
          agent_revision: root.agent_revision,
          journal_position: 0
        )
      ).to be(true)

      advanced = root.with(agent_revision: root.agent_revision + 1)
      persistence.agents.save(
        root.agent_id,
        expected_revision: root.agent_revision,
        root: advanced
      )

      expect do
        persistence.assert_agent_watermark!(
          agent_id: root.agent_id,
          agent_revision: root.agent_revision,
          journal_position: 0
        )
      end.to raise_error(Phronomy::Persistence::ConflictError, /agent revision/)
    end

    it "rejects a Journal position advance even when Agent revision is unchanged" do
      persistence.agents.create(root)
      appended = persistence.journals.append(
        root.agent_id,
        expected_position: 0,
        records: [
          Phronomy::Agent::JournalRecord.new(
            agent_id: root.agent_id,
            kind: :knowledge,
            channel: :context,
            role: :user,
            content_ref: persistence.contents.put_text("fact")
          )
        ]
      )
      expect(appended.first.sequence).to eq(1)

      stored = persistence.coordinator.backend.view.streams("agent.journal").read(stream: root.agent_id).first.record
      expect(stored).to be_a(Phronomy::Storage::DurableRecord)
      expect(stored.record_type).to eq("phronomy.journal_record")

      expect do
        persistence.assert_agent_watermark!(
          agent_id: root.agent_id,
          agent_revision: root.agent_revision,
          journal_position: 0
        )
      end.to raise_error(Phronomy::Persistence::ConflictError, /journal position/)
    end
  end

  it "does not expose transient activations as a Persistence repository" do
    expect(persistence).not_to respond_to(:activations)
  end
end
