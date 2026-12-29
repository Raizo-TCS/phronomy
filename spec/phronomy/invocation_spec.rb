# frozen_string_literal: true

require "spec_helper"

RSpec.describe Phronomy::Invocation do
  let(:result) { Phronomy::AsyncResult }

  %i[run run_async compose compose_async].each do |api|
    describe ".#{api}" do
      let(:compose) { api.to_s.start_with?("compose") }

      def start(api, *args, &block)
        value = described_class.public_send(api, *args, &block)
        return value unless api.to_s.end_with?("_async")

        expect(value).to be_a(Phronomy::AsyncResult)
        value.wait_result(timeout: 5)
      end

      it "returns a single value, including false" do
        action = compose ? ->(inv) { result.completed(inv.context.nil?) } : -> { false }
        expect(start(api, &action)).to be(false)
      end

      it "treats even a single Proc as data when given a mapping block" do
        job = -> { raise "must not be invoked" }
        action = compose ? ->(item, _inv) { result.completed(item) } : ->(item) { item }
        outcomes = start(api, [job], &action)
        expect(outcomes).to be_frozen
        expect(outcomes.size).to eq(1)
        expect(outcomes.first).to be_a(Phronomy::Execution::Outcome).and be_frozen
        expect(outcomes.first.value).to equal(job)
      end

      it "retains one record per position for independent and duplicate jobs" do
        job = compose ? ->(_inv) { result.completed(nil) } : -> {}
        other = compose ? ->(_inv) { result.completed(2) } : -> { 2 }
        outcomes = start(api, [job, other, job])
        expect(outcomes.map(&:value)).to eq([nil, 2, nil])
        expect(outcomes.map(&:index)).to eq([0, 1, 2])
        expect(outcomes.map(&:status)).to eq([:completed] * 3)
        expect(start(api, [])).to eq([])
      end

      it "validates the entire request before accepting any operation" do
        calls = []
        action = proc { calls << true }
        expect { described_class.public_send(api) }.to raise_error(ArgumentError)
        expect { described_class.public_send(api, nil, &action) }.to raise_error(TypeError)
        expect { described_class.public_send(api, [], [], &action) }.to raise_error(ArgumentError)
        expect { described_class.public_send(api, max_concurrency: nil, &action) }.to raise_error(ArgumentError)
        expect { described_class.public_send(api, [action, Object.new]) }.to raise_error(TypeError, /items\[1\]/)
        expect { described_class.public_send(api, [1], max_concurrency: 0, &action) }.to raise_error(ArgumentError)
        expect(calls).to be_empty
      end
    end
  end

  it "neither unwraps a synchronous job's async handle nor wraps a starter's plain value" do
    expect { described_class.run { result.completed(1) } }.to raise_error(TypeError, /compose/)
    expect { described_class.compose { 1 } }.to raise_error(TypeError, /AsyncResult/)
    jobs = [-> { result.completed(2) }, ->(_wrong) { 3 }, -> { false }]
    outcomes = described_class.run(jobs)
    expect(outcomes.map(&:status)).to eq(%i[failed failed completed])
    expect(outcomes.map(&:error)).to match([a_kind_of(TypeError), a_kind_of(ArgumentError), nil])
    expect(outcomes.last.value).to be(false)
  end

  it "takes a shallow snapshot before starting and never replays a job for observers" do
    shared = result.deferred
    started = Queue.new
    items = %i[a b]
    batch = described_class.compose_async(items, max_concurrency: 1) do |item, _|
      started << item
      (item == :a) ? shared : result.completed(item)
    end
    expect(started.pop(timeout: 3)).to eq(:a)
    notifications = Queue.new
    2.times { batch.on_complete { notifications << true } }
    items.replace([:new])
    shared.complete(:a)
    expect(batch.wait_result(timeout: 3).map(&:value)).to eq(%i[a b])
    2.times { expect(notifications.pop(timeout: 3)).to be(true) }
    expect(started.pop(timeout: 3)).to eq(:b)
    expect(started).to be_empty
  end

  it "passes only positions, scope and control data to the runner's start operation" do
    runner = instance_double(Phronomy::InvocationRunner, backend: double("unused backend"))
    allow(runner).to receive(:start) do |scope:, max_concurrency:, deadline:, cancellation_token:, &starter|
      raise "invalid controls" if deadline || cancellation_token.cancelled? || max_concurrency != 1
      scope.count.times.reverse_each { |index| scope.record([index], starter.call(index)) }
      Phronomy::AsyncResult.completed(scope.close)
    end
    allow(Phronomy::InvocationRunner).to receive(:current).and_return(runner)
    calls = []
    records = described_class.compose(%w[a b], max_concurrency: 1) do |item, inv|
      calls << item
      result.completed([item, inv.context.class])
    end
    expect(calls).to eq(%w[b a])
    expect(records.map(&:value)).to eq(%w[a b].map { |item| [item, Phronomy::InvocationContext] })
    original = IOError.new("original")
    expect { described_class.compose { result.failed(original) } }.to raise_error(IOError) { |e| expect(e).to equal(original) }
    cancelled = result.deferred
    cancelled.cancel!(Phronomy::CancellationError.new("cancelled"))
    expect(described_class.compose_async { cancelled }.status).to eq(:cancelled)
  end

  it "never runs a synchronous job before the destination releases it" do
    pending = Queue.new
    backend = Object.new
    backend.define_singleton_method(:submit) do |**_, &work|
      handle = Phronomy::AsyncResult.deferred
      pending << -> { handle.complete(work.call) }
      handle
    end
    allow(Phronomy::RuntimeExecutionBackend).to receive(:new).and_return(backend)
    calls = []
    one = described_class.run_async { calls << 1 }
    batch = described_class.run_async([2]) { |n| calls << n }
    jobs = described_class.run_async([-> { calls << 3 }])
    releases = Array.new(3) { pending.pop(timeout: 3) }
    expect(calls).to be_empty
    releases.each(&:call)
    [one, batch, jobs].each { |handle| handle.wait_result(timeout: 3) }
    expect(calls).to contain_exactly(1, 2, 3)
  end

  it "selects one destination for a single job and both incoming deadlines without opening a parent" do
    context = Phronomy::InvocationContext.new(deadline: Phronomy::Concurrency::Deadline.in(60))
    token = Phronomy::Concurrency::CancellationToken.timeout_after(90)
    timers = []
    destination = double("destination")
    allow(destination).to receive(:after) do |_, &callback|
      timers << callback
      -> { timers.delete(callback) }
    end
    accepted = result.deferred
    allow(destination).to receive(:submit).and_return(accepted)
    expect(Phronomy::ExecutionDestination).to receive(:current).once.and_return(destination)
    expect(Phronomy::InvocationRunner).not_to receive(:new)

    task = described_class.run_async(invocation_context: context, cancellation_token: token) { :value }
    expect(task).to equal(accepted)
    expect(timers.size).to eq(2)
    accepted.complete(:value)
    expect(timers).to be_empty
  end

  it "selects once before subscribing to the parent's deadlines and submitting the batch" do
    runtime = Phronomy::Runtime.instance
    context = Phronomy::InvocationContext.new(deadline: Phronomy::Concurrency::Deadline.in(60))
    token = Phronomy::Concurrency::CancellationToken.timeout_after(90)
    expect(Phronomy::Runtime).to receive(:instance).once.and_return(runtime)

    batch = described_class.run_async([1, 2], timeout: 30, invocation_context: context,
      cancellation_token: token) { |n| n + 1 }
    expect(batch.wait_result(timeout: 5).map(&:value)).to eq([2, 3])
  end

  it "rejects a late child without registering a deadline on a new destination" do
    retained = described_class.compose { |invocation| result.completed(invocation) }
    token = Phronomy::Concurrency::CancellationToken.timeout_after(60)
    expect(Phronomy::ExecutionDestination).not_to receive(:current)
    expect {
      retained.start_child(cancellation_token: token) { raise "unexpected child" }
    }.to raise_error(Phronomy::CancellationError)
  end

  it "removes the old public entry points" do
    %i[TaskResult Blocking Runnable].each { |name| expect(Phronomy.const_defined?(name, false)).to be(false) }
    %i[run run_async].each { |name| expect(Phronomy::Execution).not_to respond_to(name) }
  end
end

RSpec.describe Phronomy::Concurrency::ResultCollector do
  it "reports positions still missing and closes once without publishing" do
    collector = described_class.new(3)
    source = Phronomy::AsyncResult.completed(false)
    progress = collector.record([0, 2], source)
    expect(progress.positions).to eq([0, 2]).and be_frozen
    expect(progress.remaining).to eq(1)
    expect(collector.record([0], source)).to be_nil
    progress = collector.record([0, 1, 1], source)
    expect(progress.positions).to eq([1])
    expect(progress.remaining).to eq(0)
    snapshot = collector.close
    expect(collector.record([0], Phronomy::AsyncResult.completed(true))).to be_nil
    expect(collector.close).to be_nil
    expect(snapshot.map(&:value)).to eq([false] * 3)
    expect(snapshot).to be_frozen
  end
end
