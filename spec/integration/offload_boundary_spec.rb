# frozen_string_literal: true

require_relative "spec_helper"
require_relative "support/factors"
require_relative "support/llm_stub"
require "logger"
require "stringio"

# Group 37: OffloadPool boundary
#
# Knowledge acquisition is no longer represented by a KnowledgeSource hierarchy.
# TC-004 therefore verifies the application-facing Embeddings async boundary,
# while TC-005 verifies the VectorStore async boundary used by retrieval code.
#
# Agent callback delivery on EventLoop is covered by
# spec/phronomy/agent/async_event_contract_spec.rb and
# spec/phronomy/llm_adapter_spec.rb, including worker/callback thread separation.
#
# No LLM required: all cases use LLMStub (WebMock) or pure-Ruby pool calls.

# Counts pool.submit invocations for the duration of a block.
# Wraps the pool's #submit method and restores it on exit.
module PoolSpy
  # Instruments +pool+ and yields a counter array (grows by 1 per submit call).
  # The original #submit behaviour is preserved.
  def self.instrument(pool)
    counts = []
    original = pool.method(:submit)
    pool.define_singleton_method(:submit) do |**kwargs, &blk|
      # Submission now has an Execution binding; retain the originating client too.
      counts << caller.join("\n")
      original.call(**kwargs, &blk)
    end
    yield counts
  ensure
    # Remove the singleton override so the pool is reusable across examples.
    class << pool
      remove_method :submit
    end
  end
end

RSpec.describe "Group 37: OffloadPool boundary", :integration do
  # Ensure a fresh Runtime pool for each example so spy state does not leak.
  around(:each) do |example|
    old_runtime = Phronomy::Runtime.replace_default_for_test(Phronomy::Runtime.new)
    example.run
  ensure
    # Shut down the per-example runtime pool gracefully.
    Phronomy::Runtime.instance.offload.shutdown(drain_timeout: 5)
    Phronomy::Runtime.restore_default_for_test(old_runtime)
  end

  let(:pool) { Phronomy::Runtime.instance.offload }

  # -------------------------------------------------------------------------
  # TC-001: agent_llm — Agent LLM call routes through OffloadPool
  # -------------------------------------------------------------------------
  describe "TC-001: agent_llm — Agent LLM call routes through OffloadPool" do
    let(:agent_class) do
      Class.new(Phronomy::Agent::Base) do
        agent_definition id: "test-agent-2", version: 1
        model "openai/gpt-oss-20b"
        provider :openai
        instructions "You are a test assistant."
      end
    end

    before { @llm = LLMStub.activate(responses: ["Hello!"]) }
    after { LLMStub.deactivate }

    it "routes the LLM call through pool.submit" do
      PoolSpy.instrument(pool) do |counts|
        result = agent_class.new.invoke("say hi")
        expect(result[:output]).to be_a(String)
        expect(counts.size).to be >= 1
      end
    end
  end

  # -------------------------------------------------------------------------
  # TC-002: offload_tool — :offloaded tool routes through pool
  # -------------------------------------------------------------------------
  describe "TC-002: offload_tool — :offloaded tool routes through pool" do
    let(:agent_class) do
      tool = IntegrationFactors::BbBlockingTool
      Class.new(Phronomy::Agent::Base) do
        agent_definition id: "test-agent-3", version: 1
        model "openai/gpt-oss-20b"
        provider :openai
        instructions "Call the tool with input 'hello'."
        tools(tool => nil)
      end
    end

    before do
      # Agent intercepts both calls from ordinary RubyLLM chat and dispatches
      # each through ToolInvocation / ToolExecutor after authorization.
      two_calls = {
        "id" => "chatcmpl-stub-0", "object" => "chat.completion", "created" => 0,
        "model" => "stub-model",
        "choices" => [{
          "index" => 0,
          "message" => {
            "role" => "assistant", "content" => nil,
            "tool_calls" => [
              {"id" => "call_1", "type" => "function",
               "function" => {"name" => "bb_blocking_tool", "arguments" => '{"input":"hello"}'}},
              {"id" => "call_2", "type" => "function",
               "function" => {"name" => "bb_blocking_tool", "arguments" => '{"input":"world"}'}}
            ]
          },
          "logprobs" => nil, "finish_reason" => "tool_calls"
        }],
        "usage" => {"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15}
      }
      @llm = LLMStub.activate(responses: [two_calls, "Done"])
    end
    after do
      LLMStub.deactivate
      Phronomy.reset_configuration!
    end

    it "reads the live Tool and Provider phases during entry on the owning loop" do
      agent = agent_class.new
      environment = agent.__execution_environment
      observations = []
      allow(environment).to receive(:session_phase).and_wrap_original do |read, id|
        read.call(id).tap { |phase| observations << [phase, environment.executing?] }
      end
      expect(agent.invoke("run tools")[:output]).to eq("Done")
      expect(observations).to include([:dispatching_tools, true], [:calling_llm, true])
    end

    it "routes the :offloaded tool call through pool.submit" do
      PoolSpy.instrument(pool) do |counts|
        result = agent_class.new.invoke("run tools")
        expect(result[:output]).to be_a(String)
        tool_dispatches = counts.grep(%r{tool/tool_executor\.rb})
        expect(tool_dispatches.size).to eq(2)
      end
    end
  end

  # -------------------------------------------------------------------------
  # TC-003: cooperative_tool — :cooperative tool does NOT use pool
  # -------------------------------------------------------------------------
  describe "TC-003: cooperative_tool — :cooperative tool does NOT use OffloadPool" do
    let(:agent_class) do
      tool = IntegrationFactors::BbCooperativeTool
      Class.new(Phronomy::Agent::Base) do
        agent_definition id: "test-agent-4", version: 1
        model "openai/gpt-oss-20b"
        provider :openai
        instructions "Call the cooperative tool with input 'test'."
        tools(tool => nil)
      end
    end

    before do
      tool_resp = LLMStub.tool_call_response("bb_cooperative_tool", {input: "test"})
      @llm = LLMStub.activate(responses: [tool_resp, "Done"])
    end
    after { LLMStub.deactivate }

    it "does NOT submit the cooperative tool call to pool.submit" do
      PoolSpy.instrument(pool) do |counts|
        result = agent_class.new.invoke("run cooperative tool")
        expect(result[:output]).to be_a(String)
        expect(counts.grep(%r{tool/tool_executor\.rb})).to be_empty
      end
    end
  end

  # -------------------------------------------------------------------------
  # TC-004: embeddings — Embeddings#embed_async routes through pool
  # -------------------------------------------------------------------------
  describe "TC-004: embeddings — Embeddings::AsyncClient#embed_async routes through pool" do
    let(:embedder) do
      Class.new(Phronomy::Embeddings::Base) do
        protected

        def perform_embed(text, _cancellation_token = nil)
          [text.length.to_f, 1.0]
        end
      end.new
    end

    it "routes embed_async through pool.submit" do
      PoolSpy.instrument(pool) do |counts|
        result = Phronomy::Embeddings::AsyncClient.new(adapter: embedder).embed_async("anything").wait_result
        expect(result).to eq([8.0, 1.0])
        expect(counts.size).to eq(1)
      end
    end
  end

  # -------------------------------------------------------------------------
  # TC-005: vector_store — VectorStore#search_async routes through pool
  # -------------------------------------------------------------------------
  describe "TC-005: vector_store — VectorStore::AsyncClient#search_async routes through pool" do
    let(:vector_store) { Phronomy::VectorStore::InMemory.new }

    before do
      vector_store.add(id: "v1", embedding: [0.5, 0.5], metadata: {content: "test"})
    end

    it "routes search_async through pool.submit" do
      PoolSpy.instrument(pool) do |counts|
        result = Phronomy::VectorStore::AsyncClient.new(backend: vector_store).search_async(query_embedding: [0.5, 0.5], k: 1).wait_result
        expect(result).to be_an(Array)
        expect(counts.size).to eq(1)
      end
    end
  end

  # -------------------------------------------------------------------------
  # TC-006: queue_full — Pool queue full raises BackpressureError
  # -------------------------------------------------------------------------
  describe "TC-006: queue_full — pool queue full raises BackpressureError" do
    let(:tiny_pool) { Phronomy::Concurrency::OffloadPool.new(pool_size: 1, queue_size: 1) }

    after { tiny_pool.shutdown(drain_timeout: 3) }

    it "raises BackpressureError when the queue is full and on_full: :raise" do
      barrier = Mutex.new
      cond = ConditionVariable.new
      hold = true

      # Fill the worker.
      tiny_pool.submit { barrier.synchronize { cond.wait(barrier) while hold } }
      # Fill the queue.
      tiny_pool.submit { "queued" }

      # Third submit must raise immediately.
      expect {
        tiny_pool.submit(on_full: :raise) { "overflow" }
      }.to raise_error(Phronomy::BackpressureError)
    ensure
      barrier.synchronize {
        hold = false
        cond.broadcast
      }
    end
  end

  it "separates dedicated admission from Blocking's default destination" do
    runtime = Phronomy::Runtime.instance
    submitter = Phronomy::RuntimeExecutionBackend.new(runtime: runtime,
      pool_provider: -> { runtime.pool(:isolated_test, size: 1, queue_size: 1) })
    started = Queue.new
    release = Queue.new
    running = Phronomy::Execution.submit(submitter: submitter, admission: :immediate) do
      started << true
      release.pop
      :first
    end
    started.pop
    waiting = Phronomy::Execution.submit(submitter: submitter, admission: :immediate) { :second }
    refusals = []
    expect {
      Phronomy::Execution.submit(submitter: submitter, admission: :immediate,
        on_rejected: ->(error) { refusals << error }) { raise "must not start" }
    }.to raise_error(Phronomy::BackpressureError) { |error| expect(refusals).to eq([error]) }
    expect {
      Phronomy::Execution.submit(submitter: submitter, admission: :wait_up_to, admission_timeout: 0,
        on_rejected: ->(error) { refusals << error }) { raise "must not start" }
    }.to raise_error(Phronomy::TimeoutError)
    expect(refusals.size).to eq(1)

    expect(Phronomy::Invocation.run_async { :default }.wait_result(timeout: 3)).to eq(:default)
    release << true
    expect(running.wait_result(timeout: 3)).to eq(:first)
    expect(waiting.wait_result(timeout: 3)).to eq(:second)
  ensure
    release << true
    runtime.pool(:isolated_test, size: 1, queue_size: 1).shutdown(drain_timeout: 3)
  end

  # -------------------------------------------------------------------------
  # TC-007: pool_shutdown — Submit after shutdown raises PoolShutdownError
  # -------------------------------------------------------------------------
  describe "TC-007: pool_shutdown — submit after shutdown raises PoolShutdownError" do
    let(:fresh_pool) { Phronomy::Concurrency::OffloadPool.new(pool_size: 1, queue_size: 10) }

    it "raises PoolShutdownError when the pool has been shut down" do
      fresh_pool.shutdown(drain_timeout: 3)
      expect {
        fresh_pool.submit { "too late" }
      }.to raise_error(Phronomy::PoolShutdownError)
    end
  end

  # -------------------------------------------------------------------------
  # TC-008: operation_timeout — Timed-out operation is marked abandoned
  # -------------------------------------------------------------------------
  describe "TC-008: operation_timeout — timed-out operation is tracked as abandoned" do
    it "fails the AsyncResult with TimeoutError and increments pool abandoned metrics after an in-flight timeout" do
      started = Queue.new
      release = Queue.new
      released = false

      op = pool.submit(timeout: 0.1) do
        started << true
        release.pop
      end

      started.pop

      expect {
        op.wait_result
      }.to raise_error(Phronomy::TimeoutError)

      expect(op).to be_done
      expect(op.status).to eq(:failed)
      expect(pool.abandoned_count).to eq(1)
      expect(pool.abandoned_active_count).to eq(1)

      release << true
      released = true

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
      until pool.abandoned_active_count.zero?
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        sleep(0.001)
      end

      expect(pool.abandoned_count).to eq(1)
      expect(pool.abandoned_active_count).to eq(0)
    ensure
      release << true unless released
    end
  end

  it "reports cancellation and physical completion through the logger active at each failure" do
    started = Queue.new
    release = Queue.new
    finished = Queue.new
    cancellation_log = StringIO.new
    completion_log = StringIO.new
    Phronomy.with_configuration do |config|
      config.logger = Logger.new(completion_log)
      token = Phronomy::Concurrency::CancellationToken.new
      token.on_cancel { raise IOError, "cancel observer" }
      task = Phronomy::Invocation.run_async(cancellation_token: token) do
        started << true
        release.pop
      end
      expect(started.pop(timeout: 3)).to be(true)
      task.on_complete { raise IOError, "result observer" }
      task.on_physical_complete { raise IOError, "worker observer" }
      task.on_physical_complete { finished << true }

      Phronomy.with_configuration do |inner|
        inner.logger = Logger.new(cancellation_log)
        token.cancel!
        expect { task.wait_result(timeout: 3) }.to raise_error(Phronomy::CancellationError)
        expect(task).not_to be_physical_complete
      end
      release << true
      expect(finished.pop(timeout: 3)).to be(true)
      expect(task.status).to eq(:cancelled)
      expect(cancellation_log.string).to include(
        "[CancellationToken] on_cancel callback raised IOError: cancel observer",
        "[AsyncResult] on_complete callback raised IOError: result observer"
      )
      expect(cancellation_log.string).not_to include("worker observer")
      expect(completion_log.string).to include("[PhysicalCompletionTask] callback raised IOError: worker observer")
      expect(completion_log.string).not_to include("cancel observer", "result observer")
    end
  ensure
    release.close
  end
end

RSpec.describe "Group 37: waiting on the Runtime EventLoop", :integration do
  let(:runtime) { Phronomy::Runtime.new }

  after { runtime.shutdown }

  def on_event_loop(&action)
    observed = Phronomy::AsyncResult.deferred
    runtime.timer_queue.schedule(seconds: 0) do
      observed.complete(action.call)
    rescue => error
      observed.fail(error)
    end
    observed.wait_result(timeout: 3)
  end

  it "reports a full Tool queue once on the owning loop without waiting for a slot" do
    started = Queue.new
    release = Queue.new
    pool = runtime.offload(pool_size: 1, queue_size: 1)
    running = pool.submit(on_full: :raise) do
      started << true
      release.pop
    end
    expect(started.pop(timeout: 3)).to be(true)
    queued = pool.submit(on_full: :raise) { :queued }

    environment = Phronomy::Agent::EngineEnvironment.new(runtime: runtime)
    allow(environment).to receive(:submit).and_call_original
    agent = Class.new(Phronomy::Agent::Base) do
      agent_definition id: "tool-admission", version: 1
    end.new
    tool = IntegrationFactors::BbBlockingTool.new
    token = Phronomy::Concurrency::CancellationToken.new
    request = Phronomy::Tool::CallRequest.new(id: "call-1", name: tool.name, arguments: {input: "test"})
    child = Phronomy::Agent::ToolInvocation.new(execution_id: "full-queue", agent: agent,
      tool: tool, tool_call: request, config: {cancellation_token: token})
    child.validate!
    child.restore_state!(status: :authorized)
    child.mark_queued!
    expect(tool).not_to receive(:call)
    outcomes = on_event_loop do
      delivered = []
      child.start_execution(environment: environment) { |outcome| delivered << outcome }
      delivered
    end

    expect(outcomes.size).to eq(1)
    expect(outcomes.first.error).to be_a(Phronomy::BackpressureError)
    expect(environment).to have_received(:submit).with(admission: :immediate, cancellation_token: token).once
    release << :released
    expect(running.wait_result(timeout: 3)).to eq(:released)
    expect(queued.wait_result(timeout: 3)).to eq(:queued)
  ensure
    release.close
  end

  it "delivers a Workflow deadline once on its selected Runtime even if explicitly cancelled later" do
    environment = Phronomy::WorkflowEngineEnvironment.new(runtime: runtime)
    token = Phronomy::Concurrency::CancellationToken.timeout_after(60)
    calls = Queue.new
    timers = runtime.timer_queue
    allow(timers).to receive(:schedule).and_wrap_original do |schedule, seconds:, &callback|
      schedule.call(seconds: 0, &callback)
    end
    subscription = environment.subscribe_cancellation(token) { calls << runtime.event_loop_current? }
    expect(calls.pop(timeout: 3)).to be(true)
    token.cancel!
    expect(calls).to be_empty
  ensure
    subscription&.close
  end

  it "rejects pending waits and synchronous execution with the existing diagnostics" do
    pending = Phronomy::AsyncResult.deferred
    expect { on_event_loop { pending.wait_result(timeout: 0) } }
      .to raise_error(Phronomy::EventLoopReentrancyError,
        "AsyncResult#wait_result cannot block the EventLoop thread; continue via an event")
    expect { on_event_loop { pending.join(0) } }
      .to raise_error(Phronomy::EventLoopReentrancyError,
        "AsyncResult#join cannot block the EventLoop thread; continue via an event")
    expect { on_event_loop { Phronomy::Invocation.run { raise "must not start" } } }
      .to raise_error(Phronomy::EventLoopReentrancyError, "Synchronous execution cannot block the EventLoop thread")
    expect { on_event_loop { Phronomy::Invocation.compose([]) {} } }
      .to raise_error(Phronomy::EventLoopReentrancyError, "Synchronous composition cannot block the EventLoop thread")
    expect { pending.wait_result(timeout: 0) }.to raise_error(Phronomy::TimeoutError)
    expect(pending.join(0)).to be_nil
    expect(pending).not_to be_done
  end

  it "rejects a caller-defined operation without registering its name on the loop" do
    expect { on_event_loop { Phronomy::WaitPolicy.check!("Report export") } }
      .to raise_error(Phronomy::EventLoopReentrancyError, "Report export cannot block the EventLoop thread")
  end

  it "allows settled reads and preserves the original failure" do
    completed = Phronomy::AsyncResult.completed(42)
    original = IOError.new("operation failed")
    failed = Phronomy::AsyncResult.failed(original)
    expect(on_event_loop { completed.wait_result }).to eq(42)
    expect(on_event_loop { completed.join }).to equal(completed)
    expect { on_event_loop { failed.wait_result } }.to raise_error(IOError) { |error| expect(error).to equal(original) }
    expect(on_event_loop { failed.join }).to equal(failed)
  end
end

RSpec.describe "Group 37: Invocation dispatch and completion", :integration do
  let(:runtime) { Phronomy::Runtime.new }
  let(:dispatcher) { runtime.event_loop }
  let(:result) { Phronomy::AsyncResult }
  let(:api) { Phronomy::Invocation }
  let(:token) { Phronomy::Concurrency::CancellationToken.new }

  around do |example|
    previous = Phronomy::Runtime.replace_default_for_test(runtime)
    example.run
  ensure
    runtime.shutdown(timeout: 0, cancel_grace: 1)
    Phronomy::Runtime.restore_default_for_test(previous)
  end

  it "starts a single composition on the dispatcher and executes blocking jobs elsewhere" do
    thread = Thread.current
    handle = api.compose_async do |invocation|
      raise "expected the dispatcher" unless dispatcher.current?
      api.run_async(invocation_context: invocation.context) { [dispatcher.current?, Thread.current == thread] }
    end
    expect(handle.wait_result(timeout: 5)).to eq([false, false])
    expect(api.run([1, 2]) { dispatcher.current? }.map(&:value)).to eq([false, false])
  end

  it "keeps later positions on the parent's Runtime when the new default stops" do
    replacement = Phronomy::Runtime.new
    started = Queue.new
    release = Queue.new
    batch = api.run_async([1, 2], max_concurrency: 1) do |item|
      if item == 1
        started << true
        release.pop
      end
      item + 1
    end
    expect(started.pop(timeout: 5)).to be(true)
    Phronomy::Runtime.replace_default_for_test(replacement)
    expect(replacement.shutdown(timeout: 2)).to be_clean
    release << true
    outcomes = batch.wait_result(timeout: 5)
    expect(outcomes.map(&:status)).to eq(%i[completed completed])
    expect(outcomes.map(&:value)).to eq([2, 3])
    expect { api.run { :new_request } }.to raise_error(Phronomy::RuntimeShutdownError)
  ensure
    release << true
    Phronomy::Runtime.restore_default_for_test(runtime)
    replacement.shutdown(timeout: 2)
  end

  it "resolves the timer at registration and removes it from that Runtime after a default change" do
    replacement = Phronomy::Runtime.new
    subscriptions = Phronomy::Concurrency::Subscriptions.new
    expect(runtime.__event_loop_if_initialized).to be_nil
    Phronomy::Runtime.replace_default_for_test(replacement)
    subscriptions.after(60) { raise "unexpected expiry" }
    expect(replacement.timer_queue.pending_count).to eq(1)
    Phronomy::Runtime.restore_default_for_test(runtime)
    subscriptions.close
    expect(replacement.timer_queue.pending_count).to eq(0)
    expect(runtime.__event_loop_if_initialized).to be_nil
  ensure
    subscriptions&.close
    Phronomy::Runtime.restore_default_for_test(runtime)
    replacement.shutdown(timeout: 2)
  end

  it "uses the parent's timer queue for a child deadline installed after a default change" do
    replacement = Phronomy::Runtime.new
    source = result.deferred
    ready = Queue.new
    batch = api.compose_async(timeout: 120) do |invocation|
      Phronomy::Runtime.replace_default_for_test(replacement)
      deadline = Phronomy::Concurrency::CancellationToken.timeout_after(60)
      invocation.start_child(cancellation_token: deadline) do
        ready << true
        source
      end
    end
    expect(ready.pop(timeout: 5)).to be(true)
    expect(runtime.__timer_queue.pending_count).to eq(2)
    expect(replacement.__event_loop_if_initialized).to be_nil
    source.complete(:done)
    expect(batch.wait_result(timeout: 5)).to eq(:done)
    expect(runtime.__timer_queue.pending_count).to eq(0)
  ensure
    source.complete(:cleanup) unless source.done?
    Phronomy::Runtime.restore_default_for_test(runtime)
    replacement.shutdown(timeout: 2)
  end

  it "reuses a failed child's slot and completes the batch only after every position settles" do
    first = result.deferred
    failure = IOError.new("second failed")
    started = Queue.new
    children = [first, result.failed(failure), result.completed(:third)]
    batch = api.compose_async(children, max_concurrency: 2) do |child, _|
      started << child
      child
    end

    expect(Array.new(3) { started.pop(timeout: 5) }).to eq(children)
    expect(batch).not_to be_done
    first.complete(:first)
    outcomes = batch.wait_result(timeout: 5)
    expect(outcomes.map(&:status)).to eq(%i[completed failed completed])
    expect(outcomes.map(&:value)).to eq([:first, nil, :third])
    expect(outcomes[1].error).to equal(failure)
  ensure
    first&.complete(:cleanup) unless first&.done?
  end

  it "gives another parent a turn before starting the fourth position" do
    trace = []
    source = result.deferred
    other = nil
    batch = api.compose_async([1, 2, 3, 4]) do |n, _|
      trace << n
      if n == 3
        other = api.compose_async {
          trace << :other
          result.completed(true)
        }
      end
      source.complete(:ok) if n == 4
      source
    end
    expect(batch.wait_result(timeout: 5).map(&:value)).to eq([:ok] * 4)
    expect(other.wait_result(timeout: 5)).to be(true)
    expect(trace).to eq([1, 2, 3, :other, 4])
  end

  it "advances without a resume when capacity and an empty queue permit it" do
    source = result.deferred
    starts = []
    resumes = []
    allow(dispatcher).to receive(:post_to_session).and_wrap_original do |call, event|
      resumes << event if event.type == :resume
      call.call(event)
    end
    batch = api.compose_async([1, 2, 3]) do |item, _|
      starts << item
      source.complete(true) if item == 3
      source
    end
    expect(batch.wait_result(timeout: 5).map(&:value)).to eq([true] * 3)
    expect(starts).to eq([1, 2, 3])
    expect(resumes).to be_empty
  end

  it "handles ten thousand immediate completions without recursion or duplicate starts" do
    indices = (0...10_000).to_a
    starts = []
    batch = api.compose_async(indices) do |index, _|
      starts << index
      result.completed(index)
    end
    expect(batch.wait_result(timeout: 30).map(&:value)).to eq(indices)
    expect(starts).to eq(indices)
  end

  [true, false].each do |completion_first|
    it "decides in delivery order with completion first = #{completion_first}" do
      source = result.deferred
      ready = Queue.new
      batch = api.compose_async([:item], cancellation_token: token) do
        ready << true
        source
      end
      expect(ready.pop(timeout: 5)).to be(true)
      # Queue both notifications from one turn, after the child subscription.
      runtime.timer_queue.schedule(seconds: 0) do
        source.complete(:done) if completion_first
        token.cancel!
        source.complete(:late) unless completion_first
      end
      if completion_first
        expect(batch.wait_result(timeout: 5).map(&:value)).to eq([:done])
      else
        expect { batch.wait_result(timeout: 5) }.to raise_error(Phronomy::ExecutionCancellationError) { |error|
          expect(error.outcomes.map(&:status)).to eq([:unfinished])
        }
      end
    end
  end

  %i[draining stopping].each do |phase|
    it "keeps a registered parent's timer usable when start runs during #{phase}" do
      reached = Queue.new
      release = Queue.new
      starts = Queue.new
      timers = runtime.timer_queue
      allow(dispatcher).to receive(:dispatch).and_wrap_original do |deliver, event|
        if event.type == :start
          reached << true
          raise "start gate timed out" unless release.pop(timeout: 5)
        end
        deliver.call(event)
      end
      allow(dispatcher).to receive(:wait_until_idle).and_wrap_original do |wait, deadline|
        release << true if runtime.state == phase
        wait.call(deadline)
      end
      handle = api.compose_async(timeout: 60) do
        starts << [runtime.state, timers.pending_count]
        result.completed(:done)
      end
      expect(reached.pop(timeout: 5)).to be(true)
      shutdown = runtime.shutdown(timeout: (phase == :draining) ? 5 : 0, cancel_grace: 5)
      expect(handle.wait_result(timeout: 5)).to eq(:done)
      expect(starts.pop(timeout: 1)).to eq([phase, 1])
      expect(timers.pending_count).to eq(0)
      expect(shutdown).to be_clean
    ensure
      release << true
    end
  end

  it "rejects new parents while draining without starting any child" do
    dispatcher.begin_draining
    calls = []
    handle = api.compose_async {
      calls << true
      result.completed(:unexpected)
    }
    expect { handle.wait_result(timeout: 5) }.to raise_error(Phronomy::RuntimeShutdownError)
    expect(calls).to be_empty
  end

  it "reports uncertain admission once, preserving the error without retrying" do
    original = IOError.new("lost acknowledgement")
    expect(dispatcher).to receive(:register).once.and_raise(original)
    expect { api.compose([1, 2]) { raise "unexpected start" } }.to raise_error(Phronomy::ExecutionIncompleteError) { |error|
      expect(error.cause).to equal(original)
      expect(error.outcomes.map(&:status)).to eq([:unfinished, :unfinished])
    }
  end

  it "retains an explicit pre-admission rejection without posting any job" do
    original = IOError.new("queue refused start")
    expect(dispatcher).to receive(:enqueue).once.and_raise(original)
    task = api.compose_async { raise "must not start" }
    expect { task.wait_result(timeout: 5) }.to raise_error(IOError) { |error| expect(error).to equal(original) }
    expect(dispatcher).to be_idle
  end

  it "releases an admitted parent when the registration reply is lost" do
    original = Phronomy::RuntimeShutdownError.new("lost after admission")
    allow(dispatcher).to receive(:register).and_wrap_original do |call, *args, **options|
      call.call(*args, **options)
      raise original
    end
    child = result.deferred
    task = api.compose_async { child }
    expect { task.wait_result(timeout: 5) }.to raise_error(Phronomy::ExecutionIncompleteError)
    expect(dispatcher.wait_until_idle(Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2)).to be(true)
    expect(child).not_to be_done
  ensure
    child&.complete(:external)
  end

  it "keeps recorded values and leaves external work alone when delivery stops" do
    child = result.deferred
    started = Queue.new
    task = api.compose_async([1, 2, 3], max_concurrency: 1) do |item, _|
      next result.completed(:first) if item == 1
      started << item
      child
    end
    expect(started.pop(timeout: 5)).to eq(2)
    runtime.shutdown(timeout: 0, cancel_grace: 0)
    expect { task.wait_result(timeout: 5) }.to raise_error(Phronomy::ExecutionIncompleteError) { |error|
      expect(error.outcomes.map(&:status)).to eq([:completed, :unfinished, :unfinished])
      expect(error.outcomes.first.value).to eq(:first)
      expect(error.cause).to be_a(Phronomy::RuntimeShutdownError)
    }
    expect(child).not_to be_done
    expect(started).to be_empty
  ensure
    child&.complete(:external)
  end

  it "retains interrupted progress if a resume cannot be queued" do
    calls = []
    allow(dispatcher).to receive(:post_to_session).and_wrap_original do |call, event|
      (event.type == :resume) ? false : call.call(event)
    end
    task = api.compose_async([1, 2]) { |i, _|
      calls << i
      result.completed(i)
    }
    expect { task.wait_result(timeout: 5) }.to raise_error(Phronomy::ExecutionIncompleteError) { |error|
      expect(error.cause).to be_a(Phronomy::RuntimeShutdownError)
      expect(error.outcomes.map(&:status)).to eq([:unfinished, :unfinished])
    }
    expect(calls).to eq([1])
  end

  it "allows a due timer to run between starters even with an empty queue" do
    time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    timers = runtime.timer_queue
    timers.instance_variable_set(:@clock, -> { time })
    source = result.deferred
    sequence = []
    timers.schedule(seconds: 30) { sequence << :timer }
    batch = api.compose_async([1, 2]) do |index, _|
      sequence << index
      time += 31 if index == 1
      source.complete(true) if index == 2
      source
    end
    expect(batch.wait_result(timeout: 5).size).to eq(2)
    expect(sequence).to eq([1, :timer, 2])
  end

  def fail_dispatch_on(type)
    observed = Queue.new
    allow(runtime).to receive(:__event_loop_failed).and_wrap_original do |notify, error|
      notify.call(error)
      observed << error
    end
    allow(dispatcher).to receive(:dispatch).and_wrap_original do |delivery, event|
      raise IOError, "injected failure before #{type}" if event.type == type
      delivery.call(event)
    end
    observed
  end

  it "keeps a delivered value and leaves the next job unstarted when resume delivery fails" do
    observed = fail_dispatch_on(:resume)
    # The immediate first result queues child_completed before the resume.
    handle = api.compose_async([1, 2], timeout: 60) { |index, _| result.completed(index) }
    expect { handle.wait_result(timeout: 5) }.to raise_error(Phronomy::ExecutionIncompleteError) { |error|
      expect(error.outcomes.map(&:status)).to eq([:completed, :unfinished])
      expect(error.cause).to equal(observed.pop(timeout: 5))
      expect(error.cause.message).to include("before resume")
    }
    expect(runtime.__timer_queue.pending_count).to eq(0)
    expect { api.compose { result.completed(:unexpected) } }.to raise_error(Phronomy::RuntimeShutdownError)
  end

  it "does not record a settled result until the parent handles its completion" do
    observed = fail_dispatch_on(:child_completed)
    original = result.completed(:done)
    handle = api.compose_async([original]) { |source, _| source }
    expect { handle.wait_result(timeout: 5) }.to raise_error(Phronomy::ExecutionIncompleteError) { |error|
      expect(error.outcomes.map(&:status)).to eq([:unfinished])
      expect(error.cause).to equal(observed.pop(timeout: 5))
    }
    expect(original.wait_result).to eq(:done)
  end

  %i[completed cancelled timeout].each do |decision|
    it "preserves #{decision} if delivery fails after the terminal decision" do
      observed = fail_dispatch_on(:finished)
      pending = result.deferred
      timer = runtime.timer_queue
      time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      timer.instance_variable_set(:@clock, -> { time })
      handle = api.compose_async(timeout: 30, cancellation_token: token) do
        case decision
        when :completed then pending.complete(:value)
        when :cancelled then token.cancel!
        when :timeout then time += 31
        end
        pending
      end
      expect(observed.pop(timeout: 5)).to be_a(IOError)
      case decision
      when :completed
        expect(handle.wait_result(timeout: 5)).to eq(:value)
      when :cancelled
        expect { handle.wait_result(timeout: 5) }.to raise_error(Phronomy::ExecutionCancellationError)
      when :timeout
        expect { handle.wait_result(timeout: 5) }.to raise_error(Phronomy::ExecutionTimeoutError)
      end
      expect(timer.pending_count).to eq(0)
      expect(runtime.state).to eq(:failed)
    ensure
      pending&.complete(:external)
    end
  end
end
