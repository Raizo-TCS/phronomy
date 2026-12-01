# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Agent recovery through the original identity receipt" do
  let(:persistence) { Phronomy::PersistenceComposition.in_memory.agent }
  let(:agent_class) do
    Class.new(Phronomy::Agent::Base) do
      agent_definition id: "identity-receipt-recovery", version: 1
    end
  end
  let(:key) { "agent-with-identity-receipt" }
  let(:lost_reply) { IOError.new("driver lost the identity transaction reply") }

  def lose_reply(outcome, fail_read: false, &after)
    calls = 0
    allow(persistence.coordinator.backend).to receive(:transaction).and_wrap_original do |original, &work|
      calls += 1
      if calls == 1
        original.call do |view|
          result = work.call(view)
          raise lost_reply if outcome == :rollback
          result
        end
        after&.call
        raise lost_reply
      elsif calls == 2 && fail_read
        raise IOError, "identity evidence unavailable"
      else
        original.call(&work)
      end
    end
  end

  def observe = agent_class.reconcile_identity(key, persistence: persistence)

  it "returns the created Agent after a lost backend commit reply without replaying its journal write" do
    lose_reply(:commit)

    agent = agent_class.create(agent_id: key, persistence: persistence, knowledge: ["original knowledge"])

    expect(agent_class.get(key)).to equal(agent)
    expect(persistence.journals.read(key).map(&:sequence)).to eq([1])
    expect(observe).to be_nil
  end

  it "releases a rolled-back create and permits a fresh create" do
    lose_reply(:rollback)

    expect { agent_class.create(agent_id: key, persistence: persistence) }.to raise_error(lost_reply)
    expect(agent_class.get(key)).to be_nil
    expect(persistence.exist?(key)).to be(false)
    expect(agent_class.create(agent_id: key, persistence: persistence)).to equal(agent_class.get(key))
  end

  it "releases the purged Agent after its commit reply was lost" do
    agent = agent_class.create(agent_id: key, persistence: persistence)
    lose_reply(:commit)

    expect(agent.purge!).to be(true)
    expect(agent_class.get(key)).to be_nil
    expect(persistence.exist?(key)).to be(false)
    expect(agent.purge!).to be(true)
    expect(observe).to be_nil
  end

  it "restores the original live Agent after a rolled-back purge" do
    agent = agent_class.create(agent_id: key, persistence: persistence, knowledge: ["retained"])
    lose_reply(:rollback)

    expect { agent.purge! }.to raise_error(lost_reply)
    expect(agent_class.get(key)).to equal(agent)
    expect(agent.knowledge_snapshot.map(&:content)).to eq(["retained"])
    expect(observe).to be_nil
  end

  it "lets the original Store prove a committed create after a failed first read" do
    lose_reply(:commit, fail_read: true)
    expect { agent_class.create(agent_id: key, persistence: persistence) }.to raise_error(lost_reply)
    expect { agent_class.get(key) }.to raise_error(Phronomy::Error, /requires durable recovery/)
    foreign_store = Phronomy::PersistenceComposition.in_memory.agent
    expect { agent_class.reconcile_identity(key, persistence: foreign_store) }.to raise_error(ArgumentError, /original class and Store/)

    expect(observe).to eq(:committed)
    expect(agent_class.get(key)).to be_nil
    expect(agent_class.load(key, persistence: persistence)).to equal(agent_class.get(key))
  end

  it "lets the original Store prove a rolled-back purge after a failed first read" do
    agent = agent_class.create(agent_id: key, persistence: persistence)
    lose_reply(:rollback, fail_read: true)
    expect { agent.purge! }.to raise_error(lost_reply)
    expect { agent_class.get(key) }.to raise_error(Phronomy::Error, /requires durable recovery/)

    expect(observe).to eq(:not_committed)
    expect(agent_class.get(key)).to equal(agent)
  end

  it "lets the original Store prove a rolled-back create after a failed first read" do
    lose_reply(:rollback, fail_read: true)
    expect { agent_class.create(agent_id: key, persistence: persistence) }.to raise_error(lost_reply)

    expect(observe).to eq(:not_committed)
    expect(agent_class.get(key)).to be_nil
    expect(agent_class.create(agent_id: key, persistence: persistence)).to equal(agent_class.get(key))
  end

  it "lets the original Store prove a committed purge after a failed first read" do
    agent = agent_class.create(agent_id: key, persistence: persistence)
    lose_reply(:commit, fail_read: true)
    expect { agent.purge! }.to raise_error(lost_reply)

    expect(observe).to eq(:committed)
    expect(agent_class.get(key)).to be_nil
    expect { agent.transcript }.to raise_error(Phronomy::AgentPurgedError)
    expect(persistence.exist?(key)).to be(false)
  end

  it "does not adopt a same-ID replacement as the result of a lost purge reply" do
    agent = agent_class.create(agent_id: key, persistence: persistence)
    restore_replacement = lambda do
      writer = Phronomy::Agent::StateWriter.new(persistence: persistence, agent_id: key)
      change = Phronomy::Agent::IdentityWrite.new(agent_id: key, kind: :create, agent_class: agent_class)
      writer.create_root(definition: agent_class.agent_definition, context: nil,
        knowledge: ["replacement"], metadata: {}, retention: nil, write: change)
    end

    lose_reply(:commit, &restore_replacement)
    expect { agent.purge! }.to raise_error(lost_reply)
    expect { agent_class.get(key) }.to raise_error(Phronomy::Error, /requires durable recovery/)
    expect(observe).to eq(:superseded)
    expect(agent_class.get(key)).to be_nil
    expect { agent.transcript }.to raise_error(Phronomy::AgentPurgedError)
    expect(agent.purge!).to be(true)
    expect(persistence.knowledge_snapshot(agent_id: key).map(&:content)).to eq(["replacement"])
  end

  it "prevents an old live reference from purging a newer incarnation" do
    agent = agent_class.create(agent_id: key, persistence: persistence)
    store = persistence
    # Reuse the exact identity mutation path from a different Runtime.
    environment = Phronomy::Agent::EngineEnvironment.new(runtime: Phronomy::Runtime.new)
    allow(Phronomy::Agent::ExecutionEnvironment).to receive(:current).and_return(environment)
    other = agent_class.load(key, persistence: store)
    expect(other.purge!).to be(true)
    replacement = agent_class.create(agent_id: key, persistence: store, knowledge: ["replacement"])

    expect { agent.purge! }.to raise_error(Phronomy::Persistence::ConflictError, /identity changed/)
    expect(replacement.knowledge_snapshot.map(&:content)).to eq(["replacement"])
  end
end
