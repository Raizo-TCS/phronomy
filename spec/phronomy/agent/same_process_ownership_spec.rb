# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Agent same-process live ownership" do
  let(:persistence) { Phronomy::PersistenceComposition.in_memory(identity_receipts: false).agent }
  let(:agent_class) do
    Class.new(Phronomy::Agent::Base) do
      agent_definition id: "same-process-owner-test", version: 1
      model "local-model"
      instructions "Test instruction"
    end
  end

  it "keeps Runtime ownership hooks out of the public Agent API" do
    agent = agent_class.create(agent_id: "agent-private-hooks", persistence: persistence)

    expect(agent.public_methods).not_to include(
      :__prepare_runtime_owner!,
      :__bind_runtime_owner!,
      :__mark_purging!,
      :__restore_live_after_purge_abort!,
      :__mark_ownership_recovery_required!,
      :__mark_purged!,
      :__release_runtime_owner!
    )
  end

  it "preserves subclass initialize keywords when agent_id is omitted" do
    custom_class = Class.new(Phronomy::Agent::Base) do
      agent_definition id: "custom-initialize-owner-test", version: 1
      model "local-model"
      instructions "Test"

      attr_reader :label

      def initialize(label:)
        @label = label
        super()
      end
    end

    agent = custom_class.new(label: "custom")

    expect(agent.label).to eq("custom")
    expect(agent.agent_id).not_to be_empty
    expect(custom_class.get(agent.agent_id)).to equal(agent)
  end

  it "lets a subclass derive agent_id inside initialize before Base state creation" do
    custom_class = Class.new(Phronomy::Agent::Base) do
      agent_definition id: "derived-id-owner-test", version: 1
      model "local-model"
      instructions "Test"

      def initialize(account:)
        super(agent_id: "account-#{account}")
      end
    end

    agent = custom_class.new(account: "42")

    expect(agent.agent_id).to eq("account-42")
    expect(custom_class.get("account-42")).to equal(agent)
  end

  it "returns the exact live instance from get and repeated load" do
    agent = agent_class.create(agent_id: "agent-a", persistence: persistence)

    expect(agent_class.get("agent-a")).to equal(agent)
    expect(persistence.agents).not_to receive(:load)
    expect(persistence.journals).not_to receive(:read)
    expect(agent_class.load("agent-a", persistence: persistence)).to equal(agent)
  end

  it "returns nil from get without consulting Persistence" do
    expect(persistence.agents).not_to receive(:load)
    expect(agent_class.get("missing-agent")).to be_nil
  end

  it "keeps load strict when no durable Agent exists" do
    expect {
      agent_class.load("missing-agent", persistence: persistence)
    }.to raise_error(Phronomy::Persistence::NotFoundError)

    expect(agent_class.get("missing-agent")).to be_nil
  end

  it "rejects new/create for an identity that is already live" do
    agent_class.create(agent_id: "agent-a", persistence: persistence)

    expect {
      agent_class.create(agent_id: "agent-a", persistence: persistence)
    }.to raise_error(Phronomy::AgentAlreadyExistsError)

    expect {
      agent_class.new(agent_id: "agent-a", persistence: persistence)
    }.to raise_error(Phronomy::AgentAlreadyExistsError)
  end

  it "rejects new/create when the identity exists durably but is not live" do
    agent_class.create(agent_id: "agent-a", persistence: persistence)
    Phronomy.reset_runtime!

    expect {
      agent_class.create(agent_id: "agent-a", persistence: persistence)
    }.to raise_error(Phronomy::AgentAlreadyExistsError)
  end

  it "hydrates a concurrently requested identity only once" do
    agent_class.create(agent_id: "agent-a", persistence: persistence)
    Phronomy.reset_runtime!

    original_load = persistence.coordinator.backend.method(:read_record)
    entered = Queue.new
    release = Queue.new
    count_mutex = Mutex.new
    load_count = 0

    persistence.coordinator.backend.define_singleton_method(:read_record) do |context, resource, **arguments|
      first = count_mutex.synchronize do
        load_count += 1
        load_count == 1
      end
      if first
        entered << true
        release.pop
      end
      original_load.call(context, resource, **arguments)
    end

    results = Queue.new
    errors = Queue.new
    threads = 2.times.map do
      Thread.new do
        results << agent_class.load("agent-a", persistence: persistence)
      rescue => error
        errors << error
      end
    end

    entered.pop
    # Give the second caller an opportunity to reach the ownership reservation.
    Thread.pass
    release << true
    threads.each(&:join)

    expect(errors.size).to eq(0)
    loaded = 2.times.map { results.pop }
    expect(loaded[0]).to equal(loaded[1])
    expect(load_count).to eq(1)
  end

  it "rejects resolving a live identity through a different Agent class" do
    other_class = Class.new(Phronomy::Agent::Base) do
      agent_definition id: "other-owner-test", version: 1
      model "local-model"
      instructions "Other"
    end
    agent_class.create(agent_id: "agent-a", persistence: persistence)

    expect {
      other_class.get("agent-a")
    }.to raise_error(Phronomy::ConfigurationError)

    expect {
      other_class.load("agent-a", persistence: persistence)
    }.to raise_error(Phronomy::ConfigurationError)
  end

  it "rejects load through a different Persistence instance while the Agent is live" do
    agent_class.create(agent_id: "agent-a", persistence: persistence)
    other_persistence = Phronomy::PersistenceComposition.in_memory.agent

    expect {
      agent_class.load("agent-a", persistence: other_persistence)
    }.to raise_error(Phronomy::ConfigurationError, /different Persistence/)
  end

  it "invalidates old Agent objects when their Runtime shuts down" do
    agent = agent_class.create(agent_id: "agent-a", persistence: persistence)
    Phronomy.reset_runtime!

    expect { agent.transcript }.to raise_error(Phronomy::RuntimeShutdownError)
    expect { agent.add_knowledge("late") }.to raise_error(Phronomy::RuntimeShutdownError)

    loaded = agent_class.load("agent-a", persistence: persistence)
    expect(loaded).not_to equal(agent)
    expect(agent_class.get("agent-a")).to equal(loaded)
  end

  it "publishes the original Agent when only the confirmed Store reply is lost" do
    allow(persistence).to receive(:transaction).and_wrap_original do |transaction, &block|
      transaction.call(&block)
      raise IOError, "reply lost after confirmed commit"
    end

    agent = agent_class.create(agent_id: "confirmed-create", persistence: persistence, knowledge: ["initial fact"])
    expect(agent_class.get(agent.agent_id)).to equal(agent)
    expect(agent.agent_root.journal_position).to eq(1)
    expect(persistence.journals.read(agent.agent_id).map(&:sequence)).to eq([1])
    expect(persistence).to have_received(:transaction).once
  end

  it "releases the purged Agent when only the confirmed Store reply is lost" do
    agent = agent_class.create(agent_id: "confirmed-purge", persistence: persistence)
    allow(persistence).to receive(:transaction).and_wrap_original do |transaction, &block|
      transaction.call(&block)
      raise ArgumentError, "reply lost after confirmed deletion"
    end

    expect(agent.purge!).to be(true)
    expect(agent.purge!).to be(true)
    expect(persistence).to have_received(:transaction).once
    expect(agent_class.get(agent.agent_id)).to be_nil
    expect(persistence.exist?(agent.agent_id)).to be(false)
    expect { agent.transcript }.to raise_error(Phronomy::AgentPurgedError)
  end

  %i[create purge].each do |operation|
    it "retains identity custody when the backend never acknowledges #{operation}" do
      id = "unconfirmed-#{operation}"
      agent = agent_class.create(agent_id: id, persistence: persistence) if operation == :purge
      backend = persistence.coordinator.backend
      lost = true
      allow(backend).to receive(:transaction).and_wrap_original do |transaction, &block|
        result = transaction.call(&block)
        if lost
          lost = false
          raise ArgumentError, "reply lost before the Store could confirm its transaction"
        end
        result
      end

      expect do
        (operation == :purge) ? agent.purge! : agent_class.create(agent_id: id, persistence: persistence)
      end.to raise_error(ArgumentError, /could confirm/)
      expect { agent_class.get(id) }.to raise_error(Phronomy::Error, /requires durable recovery/)
      expect(persistence.exist?(id)).to eq(operation == :create)
      expect { agent.transcript }.to raise_error(Phronomy::Error, /requires durable recovery/) if agent
    end

    it "retains identity custody when #{operation} loses a provisional savepoint reply" do
      id = "nested-#{operation}"
      agent = agent_class.create(agent_id: id, persistence: persistence) if operation == :purge
      allow(persistence).to receive(:transaction).and_wrap_original do |transaction, &operation_body|
        nested = false
        result = transaction.call do |records, scope|
          nested = !scope.outermost?
          operation_body.call(records, scope)
        end
        raise ArgumentError, "reply lost after a provisional savepoint" if nested
        result
      end

      expect do
        persistence.transaction do
          (operation == :purge) ? agent.purge! : agent_class.create(agent_id: id, persistence: persistence)
        end
      end.to raise_error(ArgumentError, /provisional savepoint/)

      expect { agent_class.get(id) }.to raise_error(Phronomy::Error, /requires durable recovery/)
      expect(persistence.exist?(id)).to eq(operation == :purge)
    end
  end

  it "allows ordinary hydration after the create caller leaves a confirmed commit" do
    interrupted = true
    allow(persistence).to receive(:transaction).and_wrap_original do |transaction, &block|
      result = transaction.call(&block)
      if interrupted
        interrupted = false
        throw :caller_left, :interrupted
      end
      result
    end

    result = catch(:caller_left) { agent_class.create(agent_id: "interrupted-create", persistence: persistence) }

    expect(result).to eq(:interrupted)
    expect(agent_class.get("interrupted-create")).to be_nil
    loaded = agent_class.load("interrupted-create", persistence: persistence)
    expect(agent_class.get("interrupted-create")).to equal(loaded)
  end

  it "allows a fresh hydration after an interrupted read before recovery dispatch" do
    agent = agent_class.create(agent_id: "interrupted-load", persistence: persistence)
    agent.unload!
    interrupted = Interrupt.new("host stopped hydration")
    backend = persistence.coordinator.backend
    allow(backend).to receive(:read_record).and_raise(interrupted)
    expect { agent_class.load("interrupted-load", persistence: persistence) }.to raise_error(interrupted)
    expect(agent_class.get("interrupted-load")).to be_nil
    registry = Phronomy::Agent::EngineEnvironment.current.ownership
    expect(registry.wait_until_idle(Process.clock_gettime(Process::CLOCK_MONOTONIC))).to be(true)
    allow(backend).to receive(:read_record).and_call_original
    loaded = agent_class.load("interrupted-load", persistence: persistence)
    expect(agent_class.get("interrupted-load")).to equal(loaded)
  end

  it "detaches a purged Agent when the caller leaves after the confirmed deletion" do
    agent = agent_class.create(agent_id: "interrupted-purge", persistence: persistence)
    allow(persistence).to receive(:transaction).and_wrap_original do |transaction, &block|
      transaction.call(&block)
      throw :caller_left, :interrupted
    end

    expect(catch(:caller_left) { agent.purge! }).to eq(:interrupted)
    expect(agent_class.get("interrupted-purge")).to be_nil
    expect { agent.transcript }.to raise_error(Phronomy::AgentPurgedError)
  end

  it "purges explicitly, releases the identity, and never lets the old object affect its replacement" do
    old_agent = agent_class.create(agent_id: "agent-a", persistence: persistence)
    old_agent.add_knowledge("old")

    expect(old_agent.purge!).to be true
    expect(agent_class.get("agent-a")).to be_nil
    expect { old_agent.transcript }.to raise_error(Phronomy::AgentPurgedError)
    expect { old_agent.add_knowledge("late") }.to raise_error(Phronomy::AgentPurgedError)

    replacement = agent_class.create(agent_id: "agent-a", persistence: persistence)
    replacement.add_knowledge("new")
    expect(agent_class.get("agent-a")).to equal(replacement)

    # A stale reference's idempotent second purge must not delete replacement.
    expect(old_agent.purge!).to be true
    expect(agent_class.get("agent-a")).to equal(replacement)
    expect(persistence.agents.load("agent-a").agent_id).to eq("agent-a")
  end

  it "reports not-owned for nil and a purged agent instance" do
    agent = agent_class.create(agent_id: "agent-ownership-check", persistence: persistence)
    runtime = Phronomy::Runtime.instance

    registry = Phronomy::Agent::EngineEnvironment.new(runtime: runtime).ownership
    expect(registry.owned?(nil)).to be false
    expect(registry.owned?(agent)).to be true

    agent.purge!
    expect(registry.owned?(agent)).to be false
  end

  it "raises RuntimeShutdownError when begin_purge is called on a non-live agent" do
    agent = agent_class.create(agent_id: "agent-not-live", persistence: persistence)
    agent.purge!

    registry = Phronomy::Agent::EngineEnvironment.current.ownership
    expect {
      registry.begin_purge(agent)
    }.to raise_error(Phronomy::RuntimeShutdownError)
  end

  it "raises ArgumentError when create is called with an empty agent_id" do
    expect {
      agent_class.create(agent_id: "", persistence: persistence)
    }.to raise_error(ArgumentError, /agent_id must not be empty/)
  end

  it "raises ArgumentError when load_existing internal flag is passed via public create" do
    expect {
      agent_class.new(agent_id: "x", load_existing: true, persistence: persistence)
    }.to raise_error(ArgumentError, /load_existing.*internal hydration/)
  end

  it "raises ArgumentError when shutdown is called with a negative timeout" do
    runtime = Phronomy::Runtime.new
    expect {
      runtime.shutdown(timeout: -1)
    }.to raise_error(ArgumentError, /timeout.*non-negative/)
  end

  it "raises ArgumentError when load is called without persistence" do
    expect {
      agent_class.load("some-id", persistence: nil)
    }.to raise_error(ArgumentError, /persistence is required/)
  end

  it "raises ArgumentError when load is called with an empty agent_id" do
    expect {
      agent_class.load("", persistence: persistence)
    }.to raise_error(ArgumentError, /agent_id must not be empty/)
  end

  it "clears the global instance on reset and sets a new one on next access" do
    original = Phronomy::Runtime.instance
    Phronomy.reset_runtime!
    new_runtime = Phronomy::Runtime.instance

    expect(new_runtime).not_to be(original)
  end

  it "does not clear the global instance when a non-global Runtime shuts down" do
    global = Phronomy::Runtime.instance
    local = Phronomy::Runtime.new

    local.shutdown(timeout: 2)

    expect(Phronomy::Runtime.instance).to be(global)
  end

  it "restores configuration after with_configuration block" do
    original_model = Phronomy.configuration.default_model

    Phronomy.with_configuration do |config|
      config.default_model = "test-model-override"
      expect(Phronomy.configuration.default_model).to eq("test-model-override")
    end

    expect(Phronomy.configuration.default_model).to eq(original_model)
  end
end
