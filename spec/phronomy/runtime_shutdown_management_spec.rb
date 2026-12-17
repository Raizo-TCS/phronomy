# frozen_string_literal: true

require "spec_helper"
require "timeout"

RSpec.describe "Stopped Runtime cleanup management" do
  let(:runtime) { Phronomy::Runtime.new }
  let(:participant) { double("finalizer", begin_draining: nil, wait_until_idle: false, shutdown_cleanup_ready?: true) }

  after { runtime.shutdown(timeout: 0) }

  it "resets only the explicitly finalized original default when two resets race" do
    old = Phronomy::Runtime.instance
    old.__register_shutdown_participant(key: :resource, participant: participant)
    expect(participant).to receive(:shutdown_cleanup_ready?).once.and_return(true)
    expect(participant).to receive(:after_runtime_shutdown).once
    original = old.shutdown(timeout: 0)
    expect { Phronomy::Runtime.reset_default! }.to raise_error(Phronomy::RuntimeShutdownError)
    expect(Phronomy::Runtime.instance).to equal(old)
    expect(old.reconcile_shutdown.cleanup_complete?).to be(true)

    entered = Queue.new
    resume = Queue.new
    allow(old).to receive(:shutdown).and_wrap_original do |call, **options|
      result = call.call(**options)
      if Thread.current[:late_default_reset]
        entered << true
        resume.pop
      end
      result
    end
    late_reset = Thread.new do
      Thread.current[:late_default_reset] = true
      Phronomy::Runtime.reset_default!
    end
    Timeout.timeout(2) { entered.pop }
    expect(Phronomy::Runtime.reset_default!).to equal(original)
    successor = Phronomy::Runtime.instance
    expect(successor).not_to equal(old)
    resume << true
    expect(Timeout.timeout(2) { late_reset.value }).to equal(original)
    expect(Phronomy::Runtime.instance).to equal(successor)
    expect(original.cleanup_complete?).to be(false)
  ensure
    resume&.push(true)
    late_reset&.join(2)
  end

  it "requires an original shutdown and never creates a dispatcher" do
    expect { runtime.reconcile_shutdown }.to raise_error(Phronomy::RuntimeShutdownError, /has not finished/)
    original = runtime.shutdown
    result = runtime.reconcile_shutdown
    expect(result.original_shutdown).to equal(original)
    expect(result.cleanup_complete?).to be(true)
    expect(runtime.__event_loop_if_initialized).to be_nil
  end

  it "tracks the exact admission and runs a deferred finalizer once across concurrent checks" do
    registry = Phronomy::MultiAgent::EngineEnvironment.new(runtime: runtime).admissions
    owner = Object.new
    registry.admit!(owner)
    runtime.__register_shutdown_participant(key: :resource, participant: participant)
    expect(participant).to receive(:after_runtime_shutdown).once
    original = runtime.shutdown(timeout: 0)

    waiting = runtime.reconcile_shutdown
    expect(waiting.participant_states.fetch(registry.class)).to eq(:pending)
    expect(waiting.blockers).to include(:participants_pending)
    expect(registry.release!(Object.new)).to be(false)
    expect(runtime.reconcile_shutdown.cleanup_complete?).to be(false)
    registry.release!(owner)

    reports = Array.new(3) { Thread.new { runtime.reconcile_shutdown } }.map(&:value)
    expect(reports).to all(satisfy(&:cleanup_complete?))
    expect(reports.map(&:object_id).uniq.size).to eq(3)
    expect(reports.map(&:original_shutdown)).to all(equal(original))
    expect(original.cleanup_complete?).to be(false)
    expect(runtime.shutdown).to equal(original)
    expect(runtime.state).to eq(:failed)
    expect { registry.admit!(Object.new) }.to raise_error(Phronomy::RuntimeShutdownError)
    expect(waiting.participant_states).to be_frozen
  ensure
    registry&.release!(owner)
  end

  it "waits for physical termination of an original named pool after the caller stopped waiting" do
    pool = runtime.pool(:retained, size: 1, queue_size: 1)
    entered = Queue.new
    release = Queue.new
    work = pool.submit do
      entered << true
      release.pop(timeout: 4) || raise("missing release")
      :committed
    end
    expect(entered.pop(timeout: 2)).to be(true)
    original = runtime.shutdown(timeout: 0, cancel_grace: 0)
    expect(original.cleanup_complete?).to be(false)
    expect(runtime.reconcile_shutdown.blockers).to include(:workers_active)
    release << true
    expect(work.wait_result(timeout: 2)).to eq(:committed)
    report = Timeout.timeout(2) do
      loop do
        observation = runtime.reconcile_shutdown
        break observation if observation.cleanup_complete?
        Thread.pass
      end
    end
    expect(report.cleanup_complete?).to be(true)
    expect(report.original_shutdown).to equal(original)
  ensure
    release << true
    pool&.shutdown(drain_timeout: 2)
  end

  it "never adopts an idle participant with the same key on a replacement Runtime" do
    runtime.__register_shutdown_participant(key: :resource, participant: participant)
    allow(participant).to receive(:shutdown_cleanup_ready?).and_return(false)
    original = runtime.shutdown(timeout: 0)
    replacement = Phronomy::Runtime.new
    replacement.__register_shutdown_participant(key: :resource, participant: double(begin_draining: nil, wait_until_idle: true))
    previous = Phronomy::Runtime.replace_default_for_test(replacement)
    expect(replacement.shutdown.cleanup_complete?).to be(true)

    report = runtime.reconcile_shutdown
    expect(report.original_shutdown).to equal(original)
    expect(report.participant_states).to eq(resource: :pending)
    expect(report.cleanup_complete?).to be(false)
    expect(Phronomy::Runtime.instance).to equal(replacement)
  ensure
    Phronomy::Runtime.restore_default_for_test(previous)
  end

  it "retains an original hook failure even after the participant reports ready" do
    failure = RuntimeError.new("original admission closure failed")
    allow(participant).to receive(:begin_draining).and_raise(failure)
    expect(participant).not_to receive(:after_runtime_shutdown)
    runtime.__register_shutdown_participant(key: :resource, participant: participant)
    original = runtime.shutdown(timeout: 0)
    report = runtime.reconcile_shutdown
    expect(report.original_shutdown.error).to equal(failure)
    expect(report.participant_error).to equal(failure)
    expect(report.blockers).to include(:participant_failure)
    expect(original.cleanup_complete?).to be(false)
  end

  it "keeps an unsupported owner and a transient read error identifiable by original key" do
    runtime.__register_shutdown_participant(key: :unknown, participant: double(begin_draining: nil, wait_until_idle: true))
    runtime.__register_shutdown_participant(key: :resource, participant: participant)
    failure = IOError.new("read failed")
    allow(participant).to receive(:shutdown_cleanup_ready?) { raise failure }
    expect(participant).not_to receive(:after_runtime_shutdown)
    runtime.shutdown(timeout: 0)
    report = runtime.reconcile_shutdown
    expect(report.participant_states).to eq(unknown: :unsupported, resource: :error)
    expect(report.read_errors.fetch(:resource)).to equal(failure)
    allow(participant).to receive(:shutdown_cleanup_ready?).and_return(true)
    later = runtime.reconcile_shutdown
    expect(later.read_errors).to be_empty
    expect(later.participant_states).to eq(unknown: :unsupported, resource: :ready)
    expect(later.cleanup_complete?).to be(false)
  end

  it "keeps a late finalizer failure separate from the first report and never replays it" do
    failure = IOError.new("release failed")
    runtime.__register_shutdown_participant(key: :resource, participant: participant)
    expect(participant).to receive(:after_runtime_shutdown).once.and_raise(failure)
    original = runtime.shutdown(timeout: 0)
    2.times do
      report = runtime.reconcile_shutdown
      expect(report.blockers).to include(:participant_failure)
      expect(report.participant_error).to equal(failure)
    end
    expect(original.error).to be_nil
    expect(runtime.shutdown).to equal(original)
  end

  it "propagates a finalizer Interrupt and retains its uncertain outcome across observations" do
    failure = Interrupt.new("final release interrupted")
    runtime.__register_shutdown_participant(key: :resource, participant: participant)
    expect(participant).to receive(:after_runtime_shutdown).once.and_raise(failure)
    original = runtime.shutdown(timeout: 0)
    expect { runtime.reconcile_shutdown }.to raise_error(Interrupt) { |error| expect(error).to equal(failure) }
    report = runtime.reconcile_shutdown
    expect(report.original_shutdown).to equal(original)
    expect(original.error).to be_nil
    expect(report.blockers).to include(:participant_failure)
    expect(report.participant_error).to equal(failure)
  end

  it "keeps a nonlocal exit from running an earlier finalizer again" do
    earlier = double(begin_draining: nil, wait_until_idle: false, shutdown_cleanup_ready?: true)
    runtime.__register_shutdown_participant(key: :earlier, participant: earlier)
    runtime.__register_shutdown_participant(key: :resource, participant: participant)
    expect(earlier).to receive(:after_runtime_shutdown).once
    expect(participant).to receive(:after_runtime_shutdown).once { throw :left_finalizer, :interrupted }
    original = runtime.shutdown(timeout: 0)
    expect(catch(:left_finalizer) { runtime.reconcile_shutdown }).to eq(:interrupted)
    report = runtime.reconcile_shutdown
    expect(report.original_shutdown).to equal(original)
    expect(report.blockers).to include(:participant_failure)
    expect(report.participant_error.message).to include("without confirmation")
  end

  it "remembers confirmed finalization if a management observer loses its reply" do
    runtime.__register_shutdown_participant(key: :resource, participant: participant)
    expect(participant).to receive(:after_runtime_shutdown).once
    allow(runtime).to receive(:finalize_participants).and_wrap_original do |original, owners|
      original.call(owners)
      raise Interrupt, "management reply lost"
    end
    original = runtime.shutdown(timeout: 0)
    expect { runtime.reconcile_shutdown }.to raise_error(Interrupt, /reply lost/)
    report = runtime.reconcile_shutdown
    expect(report.cleanup_complete?).to be(true)
    expect(report.original_shutdown).to equal(original)
    expect(report.participant_states).to eq(resource: :finalized)
  end

  it "keeps an abandoned dispatcher delivery after a reported receiver subsequently becomes empty" do
    control_receiver = Phronomy::Agent::EngineEnvironment.new(runtime: runtime).receiver
    entered = Queue.new
    release = Queue.new
    coordinator = Object.new
    coordinator.define_singleton_method(:deliver_on_event_loop) do |_command|
      entered << true
      release.pop(timeout: 3)
    end
    command = Struct.new(:coordinator).new(coordinator)
    expect(control_receiver.post(command)).to be(true)
    expect(entered.pop(timeout: 2)).to be(true)
    expect(control_receiver.post(command)).to be(true)
    original = runtime.shutdown(timeout: 0, cancel_grace: 0)
    expect(original.cleanup_complete?).to be(false)
    release << true
    Timeout.timeout(2) { Thread.pass while runtime.__event_loop_if_initialized.thread_alive? }
    expect(runtime.reconcile_shutdown.blockers).to include(:event_loop_incomplete, :receiver_custody_unverified)
  ensure
    release&.push(true)
  end

  it "keeps lost timer delivery after a stopped empty Agent receiver confirms its custody" do
    Phronomy::Agent::EngineEnvironment.new(runtime: runtime).registry
    runtime.timer_queue.schedule(seconds: 60) { raise "unexpected deadline delivery" }
    runtime.__register_shutdown_participant(key: :resource, participant: participant)
    expect(participant).not_to receive(:after_runtime_shutdown)
    runtime.shutdown(timeout: 0, cancel_grace: 0)
    Timeout.timeout(2) { Thread.pass while runtime.__event_loop_if_initialized.thread_alive? }
    report = runtime.reconcile_shutdown
    expect(report.blockers).to include(:timer_delivery_incomplete)
    expect(report.blockers).not_to include(:receiver_custody_unverified)
    expect(report.cleanup_complete?).to be(false)
  end
end
