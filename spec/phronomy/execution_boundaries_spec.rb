# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"

RSpec.describe "Execution responsibility boundaries" do
  it "declares the common and execution errors without runtime composition", :aggregate_failures do
    signatures = File.expand_path("../../sig/phronomy", __dir__)
    common = File.read(File.join(signatures, "common.rbs"))
    execution = File.read(File.join(signatures, "execution/errors.rbs"))

    expect(common).to include("class ConfigurationError < Error")
    expect(execution).to include("class CancellationError < Error", "class BackpressureError < Error")
  end

  it "keeps the public invocation context outside execution" do
    Phronomy.const_get(:InvocationContext)
    expect(Phronomy.const_source_location(:InvocationContext).first).to end_with("/invocation/invocation_context.rb")
  end

  it "classifies live objects independently of execution and authorization" do
    Phronomy.const_get(:ManagedObject)
    expect(Phronomy.const_source_location(:ManagedObject).first).to end_with("/common/managed_object.rb")
    expect(Phronomy::Concurrency::WorkerInputRestricted).to equal(Phronomy::ManagedObject)
  end

  it "can attach controls without a policy carrier while rejecting it at the public boundary" do
    source = Phronomy::Concurrency::CancellationToken.new
    context = Class.new { include Phronomy::ExecutionContext }.new(
      task_id: "job", parent_task_id: nil, cancellation_token: source, deadline: nil
    )
    expect(context).not_to respond_to(:approval_policy, :redaction_policy, :token_budget, :user_id)
    expect { Phronomy::Invocation.compose_async([], invocation_context: context) {} }
      .to raise_error(TypeError, /InvocationContext/)
    handle = Phronomy::Invocation.run_async(invocation_context: context) { raise "must not start" }
    expect { handle.wait_result }.to raise_error(TypeError, /InvocationContext/)
    controls = Phronomy::ExecutionControls.new(context: context, cancellation_token: nil)
    expect(controls.token).not_to be_cancelled
    source.cancel!
    expect(controls.token).to be_cancelled
  ensure
    controls&.close
  end

  it "keeps the action error hierarchy outside execution" do
    %i[InvalidAsyncWorkflowActionError InvalidAsyncEntryActionError InvalidAsyncTransitionActionError].each do |name|
      Phronomy.const_get(name)
      expect(Phronomy.const_source_location(name).first).to include("/action_errors/")
    end
  end

  it "derives a scoped child without changing the caller or losing its non-execution values" do
    policy = ->(_) { :require_approval }
    redaction = Object.new
    deadline = Phronomy::Concurrency::Deadline.in(60)
    parent = Phronomy::InvocationContext.new(user_id: "reviewer", task_id: "task", parent_task_id: "root",
      approval_policy: policy, redaction_policy: redaction, token_budget: 512, deadline: deadline)
    run = child = nil
    outcomes = Phronomy::Invocation.compose([1], invocation_context: parent) do |_, execution|
      run = execution.context
      execution.start_child(parent_task_id: "task") do |context, _|
        child = context
        Phronomy::AsyncResult.completed(:ok)
      end
    end
    expect(outcomes.first.value).to eq(:ok)
    expect(child).to be_a(Phronomy::InvocationContext)
    expect(child).not_to equal(run)
    expect(child).to have_attributes(user_id: "reviewer", task_id: "task", parent_task_id: "task", token_budget: 512)
    expect(child.approval_policy).to equal(policy)
    expect(child.redaction_policy).to equal(redaction)
    expect(child.deadline).to equal(deadline)
    expect(child.cancellation_token).to equal(run.cancellation_token)
    expect(child.__execution_scope).to equal(run.__execution_scope)
    expect(child.__execution_scope.__open?).to be(false)
    expect(run.parent_task_id).to eq("root")
    expect(parent).to have_attributes(parent_task_id: "root", cancellation_token: nil, __execution_scope: nil)
  end

  it "uses values and result composition without loading Engine" do
    source = <<~RUBY
      require "phronomy"
      deadline = Phronomy::Concurrency::Deadline.in(30)
      context = Phronomy::InvocationContext.new(deadline: deadline)
      context.merge(user_id: "preview")
      result = Phronomy::AsyncResult.completed(2).map { |v| v * 3 }
        .flat_map { |v| Phronomy::AsyncResult.completed(v + 1) }
      abort "result changed" unless result.wait_result == 7
      outcomes = Phronomy::AsyncResult.all_settled([result]).wait_result
      abort "collector changed" unless outcomes.first.value == 7
      pending = Phronomy::AsyncResult.deferred
      Phronomy::WaitPolicy.without_blocking(error_for: ->(op) { IOError.new(op.to_s) }) do
        begin
          pending.wait_result(timeout: 0)
          abort "pending wait accepted"
        rescue IOError => error
          abort "wrong operation" unless error.message == "async_result_wait"
        end
      end
      abort "runtime errors loaded by Execution" if $LOADED_FEATURES.any? { |path| path.include?("/phronomy/runtime_errors/") }
      abort "wrong error base" unless Phronomy::RuntimeShutdownReentrancyError.superclass == Phronomy::RuntimeShutdownError
      [Phronomy::EventLoopReentrancyError, Phronomy::RuntimeShutdownError, Phronomy::PoolShutdownError].each do |type|
        abort "wrong error base" unless type.superclass == Phronomy::Error
      end
      contract_file = Phronomy.const_source_location(:StoppedTerminalCustody).first
      abort "recovery contract belongs to Execution" unless contract_file.include?("/phronomy/recovery/")
      abort "stopped transfer loaded eagerly" unless Phronomy.autoload?(:StoppedTerminalTransfer)
      abort "stopped transfer factory is public" if Phronomy::StoppedTerminalCustody.respond_to?(:build_transfer)
      loaded = $LOADED_FEATURES.grep(%r{/phronomy/engine/})
      abort "mechanism loaded: \#{loaded.inspect}" unless loaded.empty?
    RUBY
    stdout, stderr, status = Open3.capture3(RbConfig.ruby,
      "-I", File.expand_path("../../lib", __dir__), "-e", source)
    expect(status.success?).to be(true), [stdout, stderr].join("\n")
  end

  it "binds a neutral scope to context and observed results, retaining the same scope" do
    ready = Queue.new
    context = observed = scope = nil
    source = Phronomy::AsyncResult.deferred
    aggregate = Phronomy::Invocation.compose_async([1]) do |_, execution|
      context = execution.context
      observed = execution.observe(source)
      scope = context.__execution_scope
      ready << true
      observed
    end
    expect(ready.pop(timeout: 2)).to be(true)
    expect(scope).to be_a(Phronomy::ExecutionScopeState)
    expect(observed.__execution_scope).to be(scope)
    expect(scope.instance_variables.map { |name| scope.instance_variable_get(name) })
      .not_to include(an_instance_of(Phronomy::Invocation))
    source.complete(:done)
    expect(aggregate.wait_result.first.value).to eq(:done)
    expect(scope.__open?).to be(false)
  end
end

RSpec.describe Phronomy::WaitPolicy do
  it "checks for a pending wait only when blocking is forbidden" do
    described_class.check!(:async_result_wait) { raise "unnecessary check" }
    described_class.without_blocking(error_for: ->(_) { raise "unexpected rejection" }) do
      expect(Phronomy::AsyncResult.completed(42).wait_result).to eq(42)
    end
  end

  it "restores nested refusal handlers on exceptions without affecting another thread" do
    pending = Phronomy::AsyncResult.deferred
    described_class.without_blocking(error_for: ->(op) { IOError.new(op.to_s) }) do
      expect(described_class.blocking_forbidden?).to be(true)
      expect(Thread.new { described_class.blocking_forbidden? }.value).to be(false)
      expect {
        described_class.without_blocking(error_for: ->(op) { ArgumentError.new(op.to_s) }) { pending.join(0) }
      }.to raise_error(ArgumentError, "async_result_join")
      expect { described_class.without_blocking(error_for: nil) {} }.to raise_error(ArgumentError)
      expect { pending.wait_result(timeout: 0) }.to raise_error(IOError, "async_result_wait")
      expect { Phronomy::Invocation.run { raise "must not start" } }.to raise_error(IOError, "Synchronous execution")
      expect { Phronomy::Invocation.compose([1]) { raise "must not start" } }.to raise_error(IOError, "Synchronous composition")
    end
    expect(described_class.blocking_forbidden?).to be(false)
    expect(pending.join(0)).to be_nil
  end
end

RSpec.describe Phronomy::ExecutionControls do
  it "registers a deadline without going back through the submission API" do
    context = Phronomy::InvocationContext.new(deadline: Phronomy::Concurrency::Deadline.in(60))
    expect(Phronomy::Execution).not_to receive(:after)
    timers = Phronomy::Runtime.instance.timer_queue
    before = timers.pending_count
    controls = described_class.new(context: context, cancellation_token: nil)
    expect(timers.pending_count).to eq(before + 1)
    controls.close
    expect(timers.pending_count).to eq(before)
  ensure
    controls&.close
  end

  it "uses only the supplied timer and releases it once even if it fires during registration" do
    context = Phronomy::InvocationContext.new(deadline: Phronomy::Concurrency::Deadline.in(60))
    timers = double("timers")
    releases = 0
    expect(timers).to receive(:after).once do |seconds, &callback|
      expect(seconds).to be_positive
      callback.call
      -> { releases += 1 }
    end
    expect(Phronomy::Runtime).not_to receive(:instance)
    controls = described_class.new(context: context, cancellation_token: nil, timers: timers)
    expect(controls.token).to be_cancelled
    2.times { controls.close }
    expect(releases).to eq(1)
  end

  [true, false].each do |track|
    it "returns the bound result and honors track_completion: #{track}" do
      token = Phronomy::Concurrency::CancellationToken.new
      context = Phronomy::InvocationContext.new(cancellation_token: token)
      controls = described_class.new(context: context, cancellation_token: nil)
      result = Phronomy::AsyncResult.deferred
      expect(controls.bind(result, track_completion: track)).to equal(result)
      result.complete(:done)
      token.cancel!
      expect(controls.token.cancelled?).to be(!track)
    ensure
      controls&.close
    end
  end
end

RSpec.describe Phronomy::InvocationControls do
  it "returns no control when none is specified" do
    expect(described_class.effective_timeout_token(Phronomy::InvocationContext.new)).to be_nil
  end

  it "preserves an explicit token even when a competing deadline is expired" do
    token = Phronomy::Concurrency::CancellationToken.new
    context = Phronomy::InvocationContext.new(cancellation_token: token,
      deadline: Phronomy::Concurrency::Deadline.in(-1))
    expect(described_class.effective_timeout_token(context)).to be(token)
    expect(token.cancelled?).to be(false)
  end

  it "cancels immediately for an expired deadline without acquiring Runtime" do
    expect(Phronomy::Runtime).not_to receive(:instance)
    context = Phronomy::InvocationContext.new(deadline: Phronomy::Concurrency::Deadline.in(-1))
    expect(described_class.effective_timeout_token(context).cancelled?).to be(true)
  end

  it "cancels at the deadline and removes the registered timer" do
    runtime = Phronomy::Runtime.instance
    context = Phronomy::InvocationContext.new(deadline: Phronomy::Concurrency::Deadline.in(0.05))
    token = described_class.effective_timeout_token(context)
    cancelled = Queue.new
    token.on_cancel { cancelled << true }
    expect(Timeout.timeout(2) { cancelled.pop }).to be(true)
    expect(token.cancelled?).to be(true)
    expect(runtime.timer_queue.pending_count).to eq(0)
  end

  it "removes a future timer when cancelled explicitly" do
    runtime = Phronomy::Runtime.instance
    context = Phronomy::InvocationContext.new(deadline: Phronomy::Concurrency::Deadline.in(30))
    token = described_class.effective_timeout_token(context)
    expect(runtime.timer_queue.pending_count).to eq(1)
    token.cancel!
    expect(runtime.timer_queue.pending_count).to eq(0)
  end
end
