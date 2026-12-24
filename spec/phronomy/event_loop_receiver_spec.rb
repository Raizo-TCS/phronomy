# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Engine execution receiver lifecycle (ADR-042; F0/F3/F4, no X0)" do
  include EventLoopExit

  let(:runtime) { Phronomy::Runtime.new }
  let(:event_loop) { runtime.event_loop }
  let(:receiver_class) do
    observed_runtime = runtime
    Class.new(Phronomy::EventLoopReceiver) do
      attr_reader :entered, :release, :stopped
      attr_accessor :fail_shutdown

      def initialize(channel:)
        super
        @entered, @release, @stopped = Queue.new, Queue.new, Queue.new
        @held = false
      end

      def deliver(message)
        assert_serial_owner!
        case message
        when :barrier
          @entered << :barrier
          @release.pop
        when :admit
          admit { @held = true }
          @entered << :admitted
        when :finish
          synchronize { @held = false }
        when :explode
          raise IOError, "dispatcher failed"
        end
      end

      def idle?
        !@held
      end

      def stopped_cleanup_ready_locked? = !@held

      define_method(:shutdown) do |error:|
        @stopped << [error, observed_runtime.__event_loop_if_initialized.current?, observed_runtime.__event_loop_if_initialized.thread_alive?]
        raise IOError, "receiver cleanup failed" if fail_shutdown
        synchronize { @held = false }
      end
    end
  end
  let(:receivers) { Phronomy::EventLoopReceiver::Registry.new(runtime: runtime) }
  let(:receiver) { receivers.fetch_or_register(receiver_class) }

  def take(queue)
    Timeout.timeout(3) { queue.pop }
  end

  def deadline
    Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3
  end

  after { runtime.shutdown(timeout: 1) }

  it "retains one receiver per key and closes registration before idleness" do
    instances = 8.times.map { Thread.new { receivers.fetch_or_register(receiver_class) } }.map(&:value)
    expect(instances.uniq).to eq([receiver])
    event_loop.begin_draining
    expect(receivers.fetch_or_register(receiver_class)).to be(receiver)
    expect { receivers.fetch_or_register(Class.new(receiver_class)) }
      .to raise_error(Phronomy::RuntimeShutdownError)
    expect(event_loop).to be_idle
  end

  it "does not create an EventLoop for a lookup on an unused Runtime" do
    expect(receivers.find(receiver_class)).to be_nil
    expect(runtime.__event_loop_if_initialized).to be_nil
  end

  it "rejects a second receiver even when its channel belongs to the same loop" do
    registered = receiver
    duplicate = receiver_class.new(channel: Phronomy::EventLoopChannel.new(event_loop))
    expect(duplicate.post(:admit, admission: true)).to be(false)
    expect(receivers.find(receiver_class)).to equal(registered)
  end

  [Phronomy::Agent::EngineEnvironment, Phronomy::WorkflowEngineEnvironment].each do |environment_class|
    it "keeps lookup distinct from registration for #{environment_class}" do
      environment = environment_class.new(runtime: runtime)
      expect(environment.existing_registry).to be_nil
      expect(runtime.__event_loop_if_initialized).to be_nil

      records = environment.registry
      second = environment_class.new(runtime: runtime)
      expect(second.existing_receiver).to equal(environment.receiver)
      expect(second.existing_registry).to equal(records)
      expect(records).not_to be_a(Phronomy::EventLoopReceiver)
      expect(records).not_to respond_to(:deliver, :post, :shutdown)
      expect(runtime.shutdown(timeout: 1)).to be_cleanup_complete
      expect(second.existing_registry).to equal(records)
      expect { second.registry }.to raise_error(Phronomy::RuntimeShutdownError)
    end
  end

  it "keeps the original Workflow participant key in the public shutdown report" do
    environment = Phronomy::WorkflowEngineEnvironment.new(runtime: runtime)
    expect(environment.existing_receiver).to be_nil
    expect(runtime.__shutdown_participant(key: Phronomy::WorkflowExecutionRegistry)).to be_nil
    target = environment.receiver
    expect(runtime.__shutdown_participant(key: Phronomy::WorkflowExecutionRegistry)).to equal(target)
    expect(runtime.shutdown(timeout: 1)).to be_cleanup_complete
    expect(runtime.reconcile_shutdown.participant_states).to eq(Phronomy::WorkflowExecutionRegistry => :finalized)
  end

  it "enforces serial access and admission with a substitute channel" do
    channel = double("channel", current?: false)
    target = Phronomy::Agent::EngineReceiver.new(channel: channel)
    expect { target.deliver(Object.new) }.to raise_error(Phronomy::Error, /serial owner/)
    allow(channel).to receive(:current?).and_return(true)
    expect(channel).to receive(:admit).with(target).and_raise(Phronomy::RuntimeShutdownError, "draining")
    expect { target.registry.admit_agent_execution("a", owner_token: Object.new) }
      .to raise_error(Phronomy::RuntimeShutdownError, "draining")
    expect(target).to be_idle
  end

  it "keeps records independent of transport and rejects a competing owner without an engine" do
    lock = Mutex.new
    synchronize = lock.method(:synchronize)
    access = {synchronize: synchronize, admit: synchronize, assert_owner: -> {}}
    agent = Phronomy::Agent::ExecutionRegistry.new(**access)
    workflow = Phronomy::WorkflowExecutionRegistry.new(**access)
    owner = Object.new
    agent.admit_agent_execution("A", owner_token: owner)
    workflow.admit_workflow("W", owner_token: owner)
    expect { agent.admit_agent_execution("A", owner_token: Object.new) }.to raise_error(Phronomy::AgentBusyError)
    expect { workflow.admit_workflow("W", owner_token: Object.new) }.to raise_error(Phronomy::Error, /already has/)
    expect(agent.agent_execution_admitted?("A")).to be(true)
    expect(workflow.workflow_admission_owner("W")).to equal(owner)
  end

  it "can substitute both registration and lookup without starting an engine" do
    target = double("delivery", registry: Object.new)
    lookup = double("lookup")
    expect(lookup).to receive(:find).with(Phronomy::Agent::EngineReceiver).ordered.and_return(nil)
    expect(lookup).to receive(:fetch_or_register).with(Phronomy::Agent::EngineReceiver).ordered.and_return(target)
    expect(lookup).to receive(:find).with(Phronomy::Agent::EngineReceiver).ordered.and_return(target)
    environment = Phronomy::Agent::EngineEnvironment.new(runtime: Object.new, receivers: lookup)
    expect(environment.existing_registry).to be_nil
    expect(environment.registry).to equal(target.registry)
    expect(environment.existing_registry).to equal(target.registry)
  end

  it "rejects unregistered and foreign-loop receivers" do
    detached = receiver_class.new(channel: Phronomy::EventLoopChannel.new(event_loop))
    expect(detached.post(:admit, admission: true)).to be(false)
    foreign_runtime = Phronomy::Runtime.new
    foreign = Phronomy::EventLoopReceiver::Registry.new(runtime: foreign_runtime).fetch_or_register(receiver_class)
    expect { event_loop.__register_execution_receiver(key: receiver_class, receiver: foreign) }
      .to raise_error(ArgumentError, /this EventLoop/)
  ensure
    foreign_runtime&.shutdown(timeout: 1)
  end

  it "counts queued admissions, drains accepted work, and rejects late admissions" do
    expect(receiver.post(:barrier)).to be(true)
    expect(take(receiver.entered)).to eq(:barrier)
    expect(receiver.post(:admit, admission: true)).to be(true)
    event_loop.begin_draining
    expect(event_loop).not_to be_idle
    expect(receiver.post(:admit, admission: true)).to be(false)

    receiver.release << true
    expect(take(receiver.entered)).to eq(:admitted)
    expect(event_loop).not_to be_idle
    expect(receiver.post(:finish)).to be(true)
    expect(event_loop.wait_until_idle(deadline)).to be(true)
    expect(runtime.shutdown(timeout: 1)).to be_cleanup_complete
    expect(receiver.post(:finish)).to be(false)
    expect(take(receiver.stopped)).to eq([nil, false, false])
  ensure
    receiver.release << true
  end

  [:before_exit, :final_timers, :after_dispatch].each do |point|
    it "notifies each receiver once when the shutdown deadline expires at #{point}" do
      pause_dispatcher_at(point)
      target = receiver
      original = stop_at_pause(runtime) do |result|
        expect(result.event_loop_status).to eq(:cancel_timeout)
        expect(result).not_to be_cleanup_complete
        expect(runtime.reconcile_shutdown).not_to be_cleanup_complete
        expect(target.stopped).to be_empty
      end

      expect(target.stopped.size).to eq(1) unless point == :after_dispatch
      2.times do
        report = runtime.reconcile_shutdown
        expect(report.original_shutdown).to equal(original)
        expect(report).to be_cleanup_complete
      end
      expect(runtime.shutdown).to equal(original)
      expect(original).not_to be_cleanup_complete
      error, owner, alive = target.stopped.pop(true)
      expect(error).to be_a(Phronomy::RuntimeShutdownError)
      on_dispatcher = point != :after_dispatch
      expect([owner, alive]).to eq([on_dispatcher, on_dispatcher])
      expect(target.stopped).to be_empty
    end
  end

  it "leaves an in-flight dispatcher failure notification with its original owner" do
    target = receiver
    event_loop.instance_variable_get(:@thread).report_on_exception = false
    entered, release = Queue.new, Queue.new
    allow(target).to receive(:shutdown).and_wrap_original do |notify, **options|
      entered << true
      release.pop(timeout: 5) || raise("missing notification release")
      notify.call(**options)
    end
    expect(target.post(:explode)).to be(true)
    take(entered)
    original = runtime.shutdown(timeout: 0, cancel_grace: 0.2)
    expect(original).not_to be_cleanup_complete
    expect(runtime.reconcile_shutdown).not_to be_cleanup_complete
    expect(target.stopped).to be_empty
    release << true
    Timeout.timeout(3) { Thread.pass while event_loop.thread_alive? }
    2.times { expect(runtime.reconcile_shutdown.original_shutdown).to equal(original) }
    error, owner, alive = target.stopped.pop(true)
    expect(error).to be_a(IOError)
    expect([owner, alive]).to eq([true, true])
    expect(target).to have_received(:shutdown).once
  ensure
    release&.push(true)
  end

  it "keeps a late shutdown failure visible without repeating receiver notifications" do
    pause_dispatcher_at(:final_timers)
    receiver.fail_shutdown = true
    later = receivers.fetch_or_register(Class.new(receiver_class))
    original = stop_at_pause(runtime)
    2.times do
      report = runtime.reconcile_shutdown
      expect(report.original_shutdown).to equal(original)
      expect(report.blockers).to include(:receiver_custody_unverified)
    end
    expect(receiver.stopped.size).to eq(1)
    expect(later.stopped.size).to eq(1)
  end

  it "does not let a continuation acquire a new admission while draining" do
    receiver
    event_loop.begin_draining
    task = Phronomy::AsyncResult.deferred(name: "illegal-admission")
    event_loop.instance_variable_get(:@thread).report_on_exception = false
    expect(receiver.post(:admit, completion: task)).to be(true)
    expect { task.wait_result(timeout: 3) }.to raise_error(Phronomy::RuntimeShutdownError)
    expect(runtime.shutdown(timeout: 1).runtime_outcome).to eq(:failed)
  end

  it "fails both the dispatching and queued requests if the loop fails" do
    first = Phronomy::AsyncResult.deferred(name: "dispatching")
    second = Phronomy::AsyncResult.deferred(name: "queued")
    event_loop.instance_variable_get(:@thread).report_on_exception = false
    receiver.post(:barrier)
    take(receiver.entered)
    receiver.post(:explode, completion: first)
    receiver.post(:admit, admission: true, completion: second)
    receiver.release << true
    [first, second].each do |task|
      expect { task.wait_result(timeout: 3) }.to raise_error(IOError, "dispatcher failed")
    end
    failure, current, alive = take(receiver.stopped)
    expect(failure).to be_a(IOError)
    expect([current, alive]).to eq([true, true])
    expect(runtime.shutdown(timeout: 1).runtime_outcome).to eq(:failed)
    expect(receiver.post(:finish)).to be(false)
  ensure
    receiver.release << true
  end

  it "retains incomplete cleanup while still visiting later receivers" do
    receiver.fail_shutdown = true
    later = receivers.fetch_or_register(Class.new(receiver_class))
    result = runtime.shutdown(timeout: 1)
    expect(result).not_to be_cleanup_complete
    expect(result.runtime_outcome).to eq(:failed)
    expect(result.error.message).to eq("receiver cleanup failed")
    expect(take(later.stopped)).to eq([nil, false, false])
  end

  it "does not grant a caller thread mutation authority" do
    registry = Phronomy::Agent::EngineEnvironment.new(runtime: runtime).registry
    expect { registry.admit_agent_execution("agent", owner_token: Object.new) }
      .to raise_error(Phronomy::Error, /only be mutated by its serial owner/)
    workflow = Phronomy::WorkflowEngineEnvironment.new(runtime: runtime).registry
    expect { workflow.admit_workflow("workflow", owner_token: Object.new) }
      .to raise_error(Phronomy::Error, /only be mutated by its serial owner/)
    expect(event_loop).to be_idle
  end
end
