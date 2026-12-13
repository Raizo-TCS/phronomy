# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Agent Runtime admission" do
  let(:persistence) { Phronomy::PersistenceComposition.in_memory.agent }

  it "rejects a competing top-level invoke on EventLoop before Persistence admission" do
    entered = Queue.new
    release = Queue.new

    agent_class = Class.new(Phronomy::Agent::Base) do
      agent_definition id: "runtime-admission-test", version: 1
      model "local-model"
      instructions "Test"

      define_method(:extract_message) do |input|
        if input == "first" && !defined?(@_acs12_blocked_once)
          @_acs12_blocked_once = true
          entered << true
          release.pop
          raise ArgumentError, "stop first request before durable admission"
        end
        super(input)
      end
    end

    agent = agent_class.create(agent_id: "agent-a", persistence: persistence)
    allow(persistence.coordinator.backend).to receive(:insert_record).and_call_original

    first = agent.invoke_async("first")
    expect(entered.pop).to be true

    second = agent.invoke_async("second")
    expect {
      second.wait_result(timeout: 1)
    }.to raise_error(Phronomy::AgentBusyError)

    # The second request was rejected by process-local EventLoop admission, and
    # the first worker is still blocked before Persistence admission.
    expect(persistence.coordinator.backend).not_to have_received(:insert_record)

    release << true
    expect {
      first.wait_result(timeout: 1)
    }.to raise_error(ArgumentError, /stop first request/)
    expect(persistence.coordinator.backend).not_to have_received(:insert_record)
  ensure
    release << true if defined?(release) && release.empty?
  end

  it "releases a known pre-durable failure so a later request can be admitted" do
    failures = 0
    agent_class = Class.new(Phronomy::Agent::Base) do
      agent_definition id: "runtime-admission-release-test", version: 1
      model "local-model"
      instructions "Test"

      define_method(:extract_message) do |input|
        if failures.zero?
          failures += 1
          raise ArgumentError, "known pre-durable failure"
        end
        raise ArgumentError, "second request reached worker"
      end
    end

    agent = agent_class.create(agent_id: "agent-a", persistence: persistence)

    expect {
      agent.invoke_async("first").wait_result(timeout: 1)
    }.to raise_error(ArgumentError, /known pre-durable failure/)

    # If the first admission leaked, this would raise AgentBusyError instead of
    # reaching the second worker-side extract_message call.
    expect {
      agent.invoke_async("second").wait_result(timeout: 1)
    }.to raise_error(ArgumentError, /second request reached worker/)
  end

  it "keeps the Runtime slot fail-closed when durable state reports an existing nonterminal execution" do
    agent_class = Class.new(Phronomy::Agent::Base) do
      agent_definition id: "runtime-admission-durable-busy-test", version: 1
      model "local-model"
      instructions "Test"
    end

    agent = agent_class.create(agent_id: "agent-a", persistence: persistence)
    calls = 0
    allow_any_instance_of(Phronomy::Agent::Persistence::ExecutionRepository).to receive(:create_active) do |_execution|
      calls += 1
      raise Phronomy::AgentBusyError, "durable execution already exists"
    end

    expect {
      agent.invoke_async("first").wait_result(timeout: 1)
    }.to raise_error(Phronomy::Agent::InitialPreparationRecoveryError) { |error|
      expect(error.original_error).to be_a(Phronomy::AgentBusyError)
      expect(error.original_error.message).to include("durable execution already exists")
      expect(error.recovery).to equal(agent.pending_initial_preparation_recovery)
    }
    expect(calls).to eq(1)

    # The durable busy result represents a nonterminal logical Execution that
    # this Runtime has not rehydrated. A second start must fail at Runtime
    # admission instead of probing Persistence again.
    expect {
      agent.invoke_async("second").wait_result(timeout: 1)
    }.to raise_error(Phronomy::AgentBusyError)
    expect(calls).to eq(1)
  end

  it "retains Runtime custody when admission capture discovers actual prior durable work" do
    agent_class = Class.new(Phronomy::Agent::Base) do
      agent_definition id: "runtime-existing-durable-admission", version: 1
      model "local-model"
      instructions "Test"
    end
    agent = agent_class.create(agent_id: "agent-a", persistence: persistence)
    Phronomy::Agent::Admission.new(persistence: persistence, root: agent.agent_root, input: "prior",
      config: {phronomy_reserved_execution_id: "prior-durable-work"}, preparation_metadata: {}).accept

    expect { agent.invoke_async("new request").wait_result(timeout: 1) }
      .to raise_error(Phronomy::Agent::InitialPreparationRecoveryError) { |error|
        expect(error.original_error).to be_a(Phronomy::AgentBusyError)
        expect(error.recovery).to equal(agent.pending_initial_preparation_recovery)
      }
    expect(agent.__execution_environment.registry.agent_execution_admitted?(agent.agent_id)).to be(true)
    expect(persistence.executions.list_active(agent.agent_id).map(&:execution_id)).to eq(["prior-durable-work"])
    expect { agent.invoke_async("another request").wait_result(timeout: 1) }
      .to raise_error(Phronomy::AgentBusyError)
  end

  it "holds Runtime admission and Agent ownership before worker-side preparation starts" do
    observations = Queue.new
    agent_class = Class.new(Phronomy::Agent::Base) do
      agent_definition id: "runtime-initial-owner-order", version: 1
      model "local-model"
      instructions "Test"
      define_method(:extract_message) do |_input|
        environment = __execution_environment
        observations << [environment.registry.agent_execution_admitted?(agent_id),
          environment.ownership.owned?(self), environment.executing?]
        raise ArgumentError, "initial worker observed its owner"
      end
    end
    agent = agent_class.create(agent_id: "agent-a", persistence: persistence)

    expect { agent.invoke_async("input").wait_result(timeout: 1) }
      .to raise_error(ArgumentError, "initial worker observed its owner")
    expect(observations.pop).to eq([true, true, false])
  end

  it "keeps Persistence create_active as the durable second line of defense" do
    source = File.read(
      File.expand_path("../../../lib/phronomy/agent/admission.rb", __dir__)
    )

    expect(source).to include("records.executions.create_active(execution)")
  end

  it "keeps Runtime shutdown waiting through Agent durability transitions" do
    registry_source = File.read(
      File.expand_path("../../../lib/phronomy/agent/execution/execution_registry.rb", __dir__)
    )
    coordinator_source = File.read(
      File.expand_path("../../../lib/phronomy/agent/execution/execution_coordinator.rb", __dir__)
    )

    idle_helper = registry_source
      .split("def agent_admission_transition_in_progress_locked?", 2)
      .fetch(1)
      .split(/^      def /, 2)
      .first
    expect(idle_helper).to include(
      "%i[admitting executing resuming cancelling terminalizing]"
    )
    expect(idle_helper).not_to include("suspended recovery_required")

    resume = coordinator_source
      .split("def begin_resume_on_event_loop", 2)
      .fetch(1)
      .split("def capture_approval_resume", 2)
      .first
    expect(resume.index("state: :resuming")).to be <
      resume.index("environment.submit(admission: :immediate)")

    terminal = coordinator_source
      .split("def submit_terminal_operation", 2)
      .fetch(1)
      .split("def terminal_view", 2)
      .first
    expect(terminal.index("state: :terminalizing")).to be <
      terminal.index("environment.submit(admission: :immediate)")
  end

  it "returns false when agent_execution_admitted? is queried for an unknown agent" do
    result = Phronomy::Agent::ExecutionRegistry.existing_for(Phronomy::Runtime.instance)&.agent_execution_admitted?("unknown-agent-id") || false
    expect(result).to be false
  end

  it "returns false when agent_execution_admitted? is called with nil" do
    result = Phronomy::Agent::ExecutionRegistry.existing_for(Phronomy::Runtime.instance)&.agent_execution_admitted?(nil) || false
    expect(result).to be false
  end

  it "returns false when agent_execution_admitted? is called on a fresh Runtime before any EventLoop exists" do
    runtime = Phronomy::Runtime.new
    result = Phronomy::Agent::ExecutionRegistry.existing_for(runtime)&.agent_execution_admitted?("any-agent-id") || false
    expect(result).to be false
    expect(runtime.__event_loop_if_initialized).to be_nil
  ensure
    runtime&.shutdown(timeout: 2)
  end

  it "raises AgentBusyError when purge! is attempted while an execution is in progress" do
    entered = Queue.new
    release = Queue.new

    busy_class = Class.new(Phronomy::Agent::Base) do
      agent_definition id: "busy-purge-test-agent", version: 1
      model "local-model"
      instructions "busy"

      define_method(:extract_message) do |input|
        entered.push(true)
        release.pop
        raise ArgumentError, "purge admission probe finished"
      end
    end

    agent = busy_class.create(agent_id: "busy-purge-agent", persistence: persistence)
    task = agent.invoke_async("work")
    Timeout.timeout(3) { entered.pop }

    expect {
      agent.purge!
    }.to raise_error(Phronomy::AgentBusyError)

    release.push(true)
    expect { task.wait_result(timeout: 3) }
      .to raise_error(ArgumentError, "purge admission probe finished")
  ensure
    release << true if release
    begin
      Phronomy.reset_runtime!
    rescue
      nil
    end
  end
end
