# frozen_string_literal: true

require "spec_helper"

RSpec.describe Phronomy::MultiAgent::TeamCoordinator do
  let(:store) { Phronomy::PersistenceComposition.in_memory.multi_agent }
  let(:worker) do
    Class.new(Phronomy::Agent::Base) { agent_definition id: "team-unit-worker", version: 1 }
  end
  let(:definition) do
    child = worker
    Class.new(described_class) do
      team_definition id: "team-unit", version: 1
      coordinator_model "model"
      coordinator_instructions "plan"
      coordinator_provider :openai
      pool size: 2, agent: child, on_error: :skip
    end
  end

  it "requires stable definition lineage at construction" do
    expect { Class.new(described_class).new(persistence: store) }.to raise_error(Phronomy::ConfigurationError, /team_definition/)
  end

  it "retains the configured coordinator, worker and pure calculation callbacks" do
    scheduler = ->(workers) { workers.first }
    aggregator = ->(assignments) { assignments.length }
    definition.schedule(&scheduler)
    definition.aggregate(&aggregator)
    expect(definition._coordinator_model).to eq("model")
    expect(definition._coordinator_instructions).to eq("plan")
    expect(definition._coordinator_provider).to eq(:openai)
    expect(definition._worker_agent).to eq(worker)
    expect(definition._pool_size).to eq(2)
    expect(definition._on_error).to eq(:skip)
    expect(definition._scheduler).to equal(scheduler)
    expect(definition._aggregator).to equal(aggregator)
  end

  it "rejects invalid pool admission settings" do
    expect { definition.pool(size: 0, agent: worker) }.to raise_error(ArgumentError)
    expect { definition.pool(size: 1, agent: Object) }.to raise_error(ArgumentError)
    expect { definition.pool(size: 1, agent: worker, on_error: :ignore) }.to raise_error(ArgumentError)
  end

  it "returns no live Team without creating a default Runtime" do
    expect(definition.get("absent")).to be_nil
    expect(Phronomy::Runtime.default_if_initialized_for_test).to be_nil
  end

  it "keeps one live owner for a Team identity" do
    team = definition.create(team_id: "owned", persistence: store)
    expect(definition.get("owned")).to equal(team)
    expect(definition.load("owned", persistence: store)).to equal(team)
    expect { definition.new(team_id: "owned", persistence: store) }.to raise_error(Phronomy::Persistence::ConflictError)
    expect { definition.load("owned", persistence: Phronomy::PersistenceComposition.in_memory.multi_agent) }.to raise_error(Phronomy::ConfigurationError)
  end

  it "does not rebind a live Team listener" do
    definition.create(team_id: "listener", persistence: store, on_event: ->(_event) {})
    expect { definition.load("listener", persistence: store, on_event: ->(_event) {}) }.to raise_error(Phronomy::ConfigurationError, /rebound/)
  end

  it "loads only an existing durable Team" do
    expect { definition.load("missing", persistence: store) }.to raise_error(Phronomy::Persistence::NotFoundError)
  end

  it "reports Team root absence with its identity while retaining the old rescue" do
    expect { definition.load("missing-team", persistence: store) }.to raise_error(Phronomy::MultiAgent::TeamNotFoundError) { |error|
      expect(error).to be_a(Phronomy::Persistence::NotFoundError)
      expect(error.team_id).to eq("missing-team")
      expect(error.code).to eq("team.not_found")
      expect(error.cause).to be_a(Phronomy::Persistence::NotFoundError)
    }
  end

  it "preserves an unknown create failure when readback also fails" do
    original = IOError.new("commit response lost")
    readback = Phronomy::Persistence::NotFoundError.new("readback unavailable")
    allow(store).to receive(:transaction).and_raise(original)
    allow(store.teams).to receive(:load).and_raise(readback)
    expect { definition.create(team_id: "uncertain", persistence: store) }.to raise_error { |error|
      expect(error).to equal(original)
      expect(error.cause).to be_nil
      expect(error).not_to be_a(Phronomy::MultiAgent::TeamNotFoundError)
    }
  end

  it "keeps duplicate durable create a state conflict after releasing live ownership" do
    definition.create(team_id: "durable", persistence: store)
    Phronomy.reset_runtime!
    expect { definition.create(team_id: "durable", persistence: store) }
      .to raise_error(Phronomy::Persistence::ConflictError)
    expect(definition.load("durable", persistence: store).team_id).to eq("durable")
  end

  it "rejects a stale Team incarnation after Runtime shutdown" do
    team = definition.create(persistence: store)
    Phronomy.reset_runtime!
    expect { team.invoke("work") }.to raise_error(Phronomy::RuntimeShutdownError)
    expect(definition.get(team.team_id)).to be_nil
    expect(definition.load(team.team_id, persistence: store)).not_to equal(team)
  end

  it "uses TeamExecution admission across different live wrappers" do
    team = definition.create(persistence: store)
    run = team.send(:admit, "one")
    expect { team.invoke("two") }.to raise_error(Phronomy::MultiAgent::TeamBusyError, /resume/) { |error|
      expect(error).not_to be_a(Phronomy::AgentBusyError)
      expect(error.team_id).to eq(team.team_id)
      expect(error.code).to eq("team.busy")
    }
    expect(team.executions.map(&:team_execution_id)).to eq([run.team_execution_id])
  end

  it "does not cancel an unrelated Team run" do
    team = definition.create(persistence: store)
    other = definition.create(persistence: store)
    run = other.send(:admit, "one")
    expect { team.cancel(run.team_execution_id) }.to raise_error(Phronomy::Persistence::ConflictError)
    expect(other.executions.first.metadata["cancel_requested"]).to be(false)
  end

  it "releases the external cancellation notification when a run completes" do
    team = definition.create(persistence: store)
    token = Phronomy::Concurrency::CancellationToken.new
    allow(team).to receive(:next_run_action).and_return([:complete, nil])
    team.invoke("empty plan", config: {cancellation_token: token})
    expect(team.executions.first.status).to eq("completed")
    expect(token.instance_variable_get(:@cancel_callbacks)).to be_empty
    token.cancel!
    expect(team.executions.first.metadata["cancel_requested"]).to be(false)
  end

  it "releases the external cancellation notification when a run raises" do
    team = definition.create(persistence: store)
    token = Phronomy::Concurrency::CancellationToken.new
    error = RuntimeError.new("planning failed")
    allow(team).to receive(:next_run_action).and_raise(error)
    expect { team.invoke("plan", config: {cancellation_token: token}) }.to raise_error { |e| expect(e).to equal(error) }
    expect(token.instance_variable_get(:@cancel_callbacks)).to be_empty
    token.cancel!
    expect(team.executions.first.metadata["cancel_requested"]).to be(false)
  end

  it "does not turn a deadline-only token into a Team cancellation notification" do
    team = definition.create(persistence: store)
    token = Phronomy::Concurrency::CancellationToken.timeout_after(-1)
    allow(team).to receive(:next_run_action).and_return([:complete, nil])
    expect(team.instance_variable_get(:@environment)).not_to receive(:submit)
    team.invoke("empty plan", config: {cancellation_token: token})
    expect(team.executions.first.status).to eq("completed")
    expect(team.executions.first.metadata["cancel_requested"]).to be(false)
    expect(token.instance_variable_get(:@cancel_callbacks)).to be_empty
  end
end
