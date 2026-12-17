# frozen_string_literal: true

require "spec_helper"
require "timeout"
require_relative "../../fixtures/synchronous_participant/offline_fixture"

RSpec.describe "Synchronous participant application through the original Runtime" do
  before do
    @gates = []
    @tool_calls = 0
    allow_any_instance_of(ParticipantApplication::CaseLookup).to receive(:execute).and_wrap_original do |original|
      @tool_calls += 1
      original.call
    end
  end

  after do
    @gates.each { |gate| gate.fetch(:release) << true }
    Phronomy::Runtime.instance.shutdown(timeout: 0.03, cancel_grace: 0.2)
  end

  def open_case(on_event: nil)
    @adapter = ParticipantApplication::OfflineFixture::Adapter.new
    Phronomy.configure { |configuration| configuration.llm_adapter = @adapter }
    @session = if on_event
      stores = Phronomy::PersistenceComposition.in_memory
      agent = ParticipantApplication::ReportAgent.create(persistence: stores.agent, on_event: on_event)
      participant = ParticipantApplication::CaseArchiveParticipant.new(stores.agent)
      {agent: agent, stores: stores, participant: participant,
       config: {phronomy_execution_participant: participant,
                cancellation_token: Phronomy::Concurrency::CancellationToken.new},
       history_released: false}
    else
      ParticipantApplication.open_session
    end
    @agent = @session.fetch(:agent)
    @participant = @session.fetch(:participant)
    @session
  end

  def start_work(version: ParticipantApplication::After)
    @work = version.start(@session, "Prepare case-42 report")
    @original = @work.fetch(:task)
    @work
  end

  def observe_work
    @work = ParticipantApplication::After.observe(@work, timeout: 8)
  end

  def result_of(task) = task.wait_result(timeout: 8)

  def owner_barrier(&action)
    completion = Phronomy::AsyncResult.deferred(name: "synchronous-participant-owner-barrier")
    receiver = Object.new
    receiver.define_singleton_method(:deliver_on_event_loop) do |_message|
      completion.complete(action ? action.call : true)
    rescue => error
      completion.fail(error)
    end
    @agent.__execution_environment.receiver.post(Struct.new(:coordinator).new(receiver), completion: completion)
    result_of(completion)
  end

  def local_custody
    owner_barrier do
      registry = @agent.__execution_environment.registry
      {session: !!registry.agent_execution_state(@participant.execution_id),
       admission: registry.agent_execution_admitted?(@agent.agent_id)}
    end
  end

  def pending_for(stage)
    method = (stage == :dispatch) ? :pending_dispatch_recovery : :pending_outcome_recovery
    @agent.public_send(method, execution_id: @participant.execution_id)
  end

  # Faults surround the actual participant-owned transaction. No callback or
  # business result is fabricated by this test's persistence failure injection.
  def configure_fault(stage:, mode:, unreadable: true)
    @fault = {armed: true, unreadable: false, calls: 0}
    allow(@participant).to receive(:commit).and_wrap_original do |original, change|
      previous = Thread.current[:synchronous_participant_application_change]
      Thread.current[:synchronous_participant_application_change] = change.kind
      original.call(change)
    ensure
      Thread.current[:synchronous_participant_application_change] = previous
    end
    allow(@participant).to receive(:guard_change).and_wrap_original do |original, change, scope|
      if @fault[:unreadable]
        @fault[:unreadable] = false
        raise IOError, "Synchronous participant immediate readback unavailable"
      end
      original.call(change, scope)
    end
    allow(@session.fetch(:stores).coordinator).to receive(:atomic).and_wrap_original do |original, *args, &transaction|
      selected = Thread.current[:synchronous_participant_application_change] == stage && @fault[:armed]
      next original.call(*args, &transaction) unless selected
      @fault[:armed] = false
      @fault[:calls] += 1
      if mode == :pre
        original.call(*args) do |scope|
          transaction.call(scope)
          @fault[:unreadable] = unreadable
          raise IOError, "Synchronous participant transaction rolled back and response lost"
        end
      else
        original.call(*args, &transaction)
        @fault[:unreadable] = unreadable
        raise IOError, "Synchronous participant transaction committed and response lost"
      end
    end
  end

  def gate_participant(stage, occurrence: 1, clear_extension: false)
    gate = {entered: Queue.new, release: Queue.new}
    @gates << gate
    calls = 0
    allow(@participant).to receive(:commit).and_wrap_original do |original, change|
      calls += 1 if change.kind == stage
      if clear_extension && change.kind == stage && calls == 1
        allow(change).to receive(:commit_in).and_wrap_original do |commit, scope, **options|
          commit.call(scope, **options, state: nil)
        end
      end
      value = original.call(change)
      if change.kind == stage && calls == occurrence
        gate.fetch(:entered) << true
        gate.fetch(:release).pop
      end
      value
    end
    gate
  end

  def count_snapshot
    {provider: @adapter.requests.size, tool: @tool_calls, participant: @participant.commits.dup}
  end

  def expect_held(stage)
    error_class = (stage == :dispatch) ? Phronomy::Agent::DispatchRecoveryError : Phronomy::Agent::OutcomeRecoveryError
    expect(observe_work.fetch(:state)).to eq(:held)
    error = @work.fetch(:observation_error)
    expect(error).to be_a(error_class)
    expect(@original.status).to eq(:failed)
    expect(@work.fetch(:recovery)).to equal(pending_for(stage))
    expect(local_custody).to eq(session: true, admission: true)
    expect { @agent.unload! }.to raise_error(Phronomy::AgentBusyError)
    error
  end

  [ParticipantApplication::Before, ParticipantApplication::After].each do |version|
    it "keeps normal report behavior and explicit cleanup for #{version.name.split("::").last}" do
      open_case
      start_work(version: version)
      @work = version.observe(@work, timeout: 8)
      expect(@work.fetch(:execution_result)).to include(output: "case-42 report ready")
      expect(@session.fetch(:stores).agent.result(@participant.execution_id)[:status]).to eq(:completed)
      expect(count_snapshot).to eq(provider: 2, tool: 1, participant: {dispatch: 2, terminal: 1})
      holds = @session.fetch(:stores).agent.retained_references(agent_id: @agent.agent_id)
      expect(holds.map(&:execution_id)).to eq([@participant.execution_id])
      expect(ParticipantApplication.close_completed_session(@work)[:state]).to eq(:closed)
      expect(@session.fetch(:stores).agent.retained_references(agent_id: @agent.agent_id)).to be_empty
      expect(ParticipantApplication::ReportAgent.get(@agent.agent_id)).to be_nil
    end
  end

  it "retries only unload after successful explicit history release" do
    open_case
    start_work
    observe_work
    allow(@agent).to receive(:unload!).and_wrap_original do |original|
      unless @unload_refused
        @unload_refused = true
        raise Phronomy::AgentBusyError, "Transient application unload refusal"
      end
      original.call
    end
    expect { ParticipantApplication.close_completed_session(@work) }.to raise_error(Phronomy::AgentBusyError)
    expect(@session[:history_released]).to be(true)
    expect(ParticipantApplication.close_completed_session(@work)[:state]).to eq(:closed)
  end

  [:dispatch, :terminal].product([:pre, :post]).each do |stage, mode|
    it "retains #{stage} #{mode} uncertainty and reports unsupported replay without repeating callbacks" do
      open_case
      configure_fault(stage: stage, mode: mode)
      start_work
      original_error = expect_held(stage)
      counts = count_snapshot
      expect(@fault[:calls]).to eq(1)
      expect(counts[:provider]).to eq((stage == :dispatch) ? 1 : 2)
      expect(counts[:tool]).to eq((stage == :dispatch) ? 0 : 1)
      @work = ParticipantApplication::After.begin_reconciliation(@work)
      @work = ParticipantApplication::After.observe_reconciliation(@work, timeout: 8)
      receipt = @work.fetch(:recovery_receipt)
      expect(receipt.outcome).to eq(:unavailable)
      expect(receipt.application_state).to eq(:pending)
      expect(receipt.error.cause.message).to include("callback replay is unavailable")
      retry_method = (stage == :dispatch) ? :retry_dispatch_async : :retry_outcome_async
      repeated = result_of(@agent.public_send(retry_method, recovery: @work.fetch(:recovery)))
      expect(repeated.outcome).to eq(:unavailable)
      expect(count_snapshot).to eq(counts)
      expect(@fault[:calls]).to eq(1)
      expect(local_custody).to eq(session: true, admission: true)
      expect(@work.fetch(:recovery)).to equal(pending_for(stage))
      expect { result_of(@original) }.to raise_error(original_error)
      expect { ParticipantApplication.close_completed_session(@work) }.to raise_error(ArgumentError)
      if stage == :terminal
        owner = @work.fetch(:recovery).send(:operation)
        expect(owner.command.terminal_view.output).to eq("case-42 report ready")
        expect(@session.fetch(:stores).agent.result(@participant.execution_id)[:status]).to eq((mode == :post) ? :completed : :active)
        expect(receipt.ownership_state).to eq(:retained)
      else
        expect(receipt).not_to be_resolved
        expect(receipt.continuation_state).to eq(:pending)
        expect(receipt).to be_physical_complete
      end
    end
  end

  [:dispatch, :terminal].each do |stage|
    it "adopts immediate complete post evidence after #{stage} response loss once" do
      open_case
      configure_fault(stage: stage, mode: :post, unreadable: false)
      start_work
      expect(observe_work.fetch(:state)).to eq(:completed)
      expect(count_snapshot).to eq(provider: 2, tool: 1, participant: {dispatch: 2, terminal: 1})
      expect(@fault[:calls]).to eq(1)
      expect(pending_for(stage)).to be_nil
      ParticipantApplication.close_completed_session(@work)
    end

    it "keeps a host timeout distinct from #{stage} worker completion" do
      open_case
      gate = gate_participant(stage)
      start_work
      Timeout.timeout(8) { gate.fetch(:entered).pop }
      @work = ParticipantApplication::After.observe(@work, timeout: 0.01)
      expect(@work[:state]).to eq(:observing)
      expect(@original).not_to be_done
      expect(local_custody).to eq(session: true, admission: true)
      expect { @agent.unload! }.to raise_error(Phronomy::AgentBusyError)
      gate.fetch(:release) << true
      expect(observe_work.fetch(:state)).to eq(:completed)
      expect(count_snapshot).to eq(provider: 2, tool: 1, participant: {dispatch: 2, terminal: 1})
      ParticipantApplication.close_completed_session(@work)
    end
  end

  [[:dispatch, true], [:dispatch, false], [:terminal, true]].each do |stage, extension|
    it "uses a fresh observation after cancellation and refused late #{stage} delivery with extension #{extension}" do
      open_case
      gate = gate_participant(stage, occurrence: extension ? 1 : 2, clear_extension: !extension)
      start_work
      Timeout.timeout(8) { gate.fetch(:entered).pop }
      stored = @session.fetch(:stores).agent.executions.load(@participant.execution_id)
      unless extension
        expect(@participant.binding).to be_a(Phronomy::Agent::ExecutionExtensionState)
        expect(stored.metadata["execution_extension"]).to be_nil
        expect(count_snapshot).to eq(provider: 1, tool: 1, participant: {dispatch: 2})
      end
      control_receiver = @agent.__execution_environment.receiver
      ready_type = (stage == :dispatch) ? Phronomy::Agent::DispatchRecoveryOperation::Ready : Phronomy::Agent::OutcomeRecoveryOperation::Ready
      reject_ready = true
      allow(control_receiver).to receive(:post).and_wrap_original do |original, message, **options|
        if reject_ready && message.is_a?(ready_type)
          false
        else
          original.call(message, **options)
        end
      end
      expect(pending_for(stage)).to be_nil
      @original.cancel!
      expect { result_of(@original) }.to raise_error(Phronomy::CancellationError)
      expect(local_custody).to eq(session: true, admission: true)
      counts = count_snapshot
      gate.fetch(:release) << true
      recovery = nil
      Timeout.timeout(8) do
        loop do
          recovery = pending_for(stage)
          break if recovery
          Thread.pass
        end
      end
      reject_ready = false
      reconcile_method = (stage == :dispatch) ? :reconcile_dispatch_async : :reconcile_outcome_async
      receipt = nil
      Timeout.timeout(8) do
        loop do
          receipt = result_of(@agent.public_send(reconcile_method, recovery: recovery))
          break if (stage == :terminal && receipt.application_state == :applied) ||
            (stage == :dispatch && receipt.physical_complete?)
          Thread.pass
        end
      end
      expect(@original.status).to eq(:cancelled)
      expect(count_snapshot).to eq(counts)
      if stage == :terminal
        expect(receipt.outcome).to eq(:confirmed_post)
        expect(receipt.ownership_state).to eq(:released)
        expect(receipt.execution.status).to eq(:completed)
        expect(receipt.execution.result).to eq("case-42 report ready")
        completed = @work.merge(state: :completed, execution_result: receipt.execution.value!)
        ParticipantApplication.close_completed_session(completed)
      else
        expect(receipt.outcome).to eq(:unavailable)
        expect(receipt.continuation_state).to eq(:pending)
        expect(local_custody).to eq(session: true, admission: true)
      end
    end
  end

  it "keeps a generic approval wait distinct from terminal owner release" do
    approvals = Queue.new
    open_case(on_event: ->(event) { approvals << event.payload.fetch(:request) if event.type == :approval_required })
    @agent.tool_approval_policy { :require_approval }
    start_work
    request = Timeout.timeout(8) { approvals.pop }
    expect(@original).not_to be_done
    expect(@session.fetch(:stores).agent.result(request.execution_id)[:status]).to eq(:suspended)
    expect(@agent.pending_outcome_recovery(execution_id: request.execution_id)).to be_nil
    @agent.tool_approval_policy { :allow }
    approved = @agent.approve_async(request.execution_id, approval_request_id: request.id, approved: true)
    expect(result_of(approved)).to include(output: "case-42 report ready")
    expect(observe_work[:state]).to eq(:completed)
    expect(count_snapshot).to eq(provider: 2, tool: 1, participant: {dispatch: 2, terminal: 2})
    ParticipantApplication.close_completed_session(@work)
  end

  [:pre, :post].each do |mode|
    it "retains an uncertain generic approval-wait save in #{mode} state" do
      open_case
      @agent.tool_approval_policy { :require_approval }
      configure_fault(stage: :terminal, mode: mode)
      start_work
      expect_held(:terminal)
      receipt = result_of(@agent.reconcile_outcome_async(recovery: @work.fetch(:recovery)))
      expect(receipt.outcome).to eq(:unavailable)
      expect(receipt.ownership_state).to eq(:retained)
      expect(receipt.saved_outcome).to be_nil
      expect(count_snapshot[:tool]).to eq(0)
      expect(@adapter.requests.size).to eq(1)
      expect(@session.fetch(:stores).agent.result(@participant.execution_id)[:status]).to eq((mode == :post) ? :suspended : :active)
    end
  end

  it "applies durable cancellation captured with a generic approval wait while the caller token stays clear" do
    open_case
    @agent.tool_approval_policy { :require_approval }
    recorded = false
    allow(@participant).to receive(:commit).and_wrap_original do |original, change|
      if change.kind == :terminal && !change.finishing? && !recorded
        recorded = true
        allow(change).to receive(:prepare_in).and_wrap_original do |prepare, scope|
          @session.fetch(:stores).agent.request_cancellation(
            agent_id: change.agent_id, execution_id: change.execution_id, scope: scope
          )
          prepare.call(scope)
        end
      end
      original.call(change)
    end
    start_work
    expect(observe_work[:state]).to eq(:observation_failed)
    expect(@work.fetch(:observation_error)).to be_a(Phronomy::CancellationError)
    expect(recorded).to be(true)
    expect(@session.fetch(:config).fetch(:cancellation_token)).not_to be_cancelled
    expect(@session.fetch(:stores).agent.result(@participant.execution_id)[:status]).to eq(:cancelled)
    expect(@tool_calls).to eq(0)
    expect(@adapter.requests.size).to eq(1)
    expect(@participant.commits[:terminal]).to eq(2)
    expect(pending_for(:terminal)).to be_nil
    expect(local_custody).to eq(session: false, admission: false)
  end

  it "releases a confirmed coordination-wait save without declaring its logical job terminal" do
    open_case
    participant_type = Class.new(ParticipantApplication::CaseArchiveParticipant) do
      def commit(change)
        @execution_id = change.execution_id
        @commits[change.kind] += 1
        change.coordinator.atomic do |scope|
          guard_change(change, scope)
          change.prepare_in(scope)
          waiting = change.kind == :terminal && change.cancel_requested
          if waiting
            @store.retain(Phronomy::Agent::Retention.new(agent_id: change.agent_id,
              execution_id: change.execution_id, owner_key: @owner_key), scope: scope)
          end
          change.commit_in(scope, pending: waiting)
        end
      end
    end
    @participant = participant_type.new(@session.fetch(:stores).agent)
    @session[:participant] = @participant
    @session.fetch(:config)[:phronomy_execution_participant] = @participant
    allow_any_instance_of(ParticipantApplication::CaseLookup).to receive(:execute) do
      @tool_calls += 1
      @session.fetch(:config).fetch(:cancellation_token).cancel!
      "case-42 archive entry"
    end
    start_work
    expect(observe_work[:state]).to eq(:observation_failed)
    expect(@work.fetch(:observation_error)).to be_a(Phronomy::CancellationError)
    expect(@original.coordination_wait_execution_id).to eq(@participant.execution_id)
    saved = @session.fetch(:stores).agent.observe_execution(
      agent_id: @agent.agent_id, execution_id: @participant.execution_id
    )
    expect(saved).to be_active
    expect(saved).not_to be_terminal
    expect(saved.cancellation_requested).to be(true)
    expect(pending_for(:terminal)).to be_nil
    expect(@tool_calls).to eq(1)
    expect(@adapter.requests.size).to eq(1)
    expect(@session.fetch(:stores).agent.retained_references(agent_id: @agent.agent_id).size).to eq(1)
  end

  [:failure, :cancellation].each do |ending|
    it "preserves an ordinary #{ending} result through the synchronous participant" do
      open_case
      calls = 0
      allow(@adapter).to receive(:perform_complete).and_wrap_original do |original, *args, **options|
        calls += 1
        if calls == 2
          if ending == :cancellation
            @session.fetch(:config).fetch(:cancellation_token).cancel!
            raise Phronomy::CancellationError, "Report cancelled after local lookup"
          end
          raise IOError, "Report Provider failed after local lookup"
        end
        original.call(*args, **options)
      end
      start_work
      expect(observe_work[:state]).to eq(:observation_failed)
      expected = (ending == :cancellation) ? :cancelled : :failed
      saved = @session.fetch(:stores).agent.result(@participant.execution_id)
      expect(saved[:status]).to eq(expected)
      expect(saved[:error]).not_to be_nil
      expect(@tool_calls).to eq(1)
      expect(calls).to eq(2)
      expect(@participant.commits[:terminal]).to eq(1)
      expect(pending_for(:terminal)).to be_nil
      expect(local_custody).to eq(session: false, admission: false)
    end
  end
end
