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
      # Submission now has a Execution binding; retain the originating client too.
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
      calls_before_tool = []
      original = pool.method(:submit)
      pool.define_singleton_method(:submit) do |**kwargs, &blk|
        calls_before_tool << caller(1, 1).first
        original.call(**kwargs, &blk)
      end

      result = agent_class.new.invoke("run cooperative tool")
      expect(result[:output]).to be_a(String)

      tool_dispatches = calls_before_tool.grep(%r{tool/tool_executor\.rb})
      expect(tool_dispatches).to be_empty
    ensure
      class << pool
        remove_method :submit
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
    submitter = Phronomy::ExecutionBinding.new(runtime: runtime,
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

    expect(Phronomy::Blocking.call_async { :default }.wait_result(timeout: 3)).to eq(:default)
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
    it "fails the TaskResult with TimeoutError and increments pool abandoned metrics after an in-flight timeout" do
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
      task = Phronomy::Blocking.call_async(cancellation_token: token) do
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
        "[TaskResult] on_complete callback raised IOError: result observer"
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
    observed = Phronomy::TaskResult.deferred
    runtime.timer_queue.schedule(seconds: 0) do
      observed.complete(action.call)
    rescue => error
      observed.fail(error)
    end
    observed.wait_result(timeout: 3)
  end

  it "rejects pending waits and synchronous execution with the existing diagnostics" do
    pending = Phronomy::TaskResult.deferred
    expect { on_event_loop { pending.wait_result(timeout: 0) } }
      .to raise_error(Phronomy::EventLoopReentrancyError,
        "TaskResult#wait_result cannot block the EventLoop thread; continue via an event")
    expect { on_event_loop { pending.join(0) } }
      .to raise_error(Phronomy::EventLoopReentrancyError,
        "TaskResult#join cannot block the EventLoop thread; continue via an event")
    expect { on_event_loop { Phronomy::Execution.run([]) {} } }
      .to raise_error(Phronomy::EventLoopReentrancyError, "Execution.run cannot run on EventLoop; use run_async")
    expect { pending.wait_result(timeout: 0) }.to raise_error(Phronomy::TimeoutError)
    expect(pending.join(0)).to be_nil
    expect(pending).not_to be_done
  end

  it "allows settled reads and preserves the original failure" do
    completed = Phronomy::TaskResult.completed(42)
    original = IOError.new("operation failed")
    failed = Phronomy::TaskResult.failed(original)
    expect(on_event_loop { completed.wait_result }).to eq(42)
    expect(on_event_loop { completed.join }).to equal(completed)
    expect { on_event_loop { failed.wait_result } }.to raise_error(IOError) { |error| expect(error).to equal(original) }
    expect(on_event_loop { failed.join }).to equal(failed)
  end
end
