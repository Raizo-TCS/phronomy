# frozen_string_literal: true

require "spec_helper"
require "json"

RSpec.describe "EventLoop-first architecture regression guards" do
  it "keeps Testing helpers out of the general public API compatibility snapshot" do
    path = File.expand_path("../fixtures/api_snapshot.json", __dir__)
    names = JSON.parse(File.read(path)).map { |entry| entry.fetch("name") }

    expect(names.grep(/\APhronomy::Testing::/)).to be_empty
  end

  it "keeps active README guidance free of removed runtime APIs" do
    readme = File.read(File.expand_path("../../README.md", __dir__))

    expect(readme).not_to include("Phronomy::Eval::")
    expect(readme).not_to include("Runtime#yield")
    expect(readme).not_to include("Runtime#yield_if_needed")
    expect(readme).not_to include("c.runtime_backend")
    expect(readme).not_to include("Configuration#runtime_backend")
    expect(readme).not_to match(/runtime_backend\s*=\s*:/)
    expect(readme).not_to include("FakeScheduler")
    expect(readme).not_to include("FiberBackend")
    expect(readme).not_to include("ThreadBackend")
    expect(readme).not_to include("Runtime.in_scheduler_context?")
    expect(readme).not_to include("BlockingAdapterPool")
    expect(readme).not_to include("Runtime#blocking_io")
    expect(readme).not_to include("blocking_io_pool_size")
    expect(readme).not_to include("blocking_io_queue_size")
    expect(readme).not_to include("execution_mode :blocking_io")
    expect(readme).not_to include("execution_mode :cpu_bound")
    expect(readme).not_to include("execution_mode :external_process")
  end

  it "keeps ADR-010 aligned with the EventLoop/FSMSession/OffloadPool control plane" do
    adr = File.read(
      File.expand_path("../../docs/decisions/010-cooperative-first-concurrency.md", __dir__)
    )

    expect(adr).to include("EventLoop")
    expect(adr).to include("FSMSession")
    expect(adr).to include("OffloadPool")
    expect(adr).to include("single caller-facing completion")
    expect(adr).to include("application-owned")
    expect(adr).to include("Production Fiber execution is not part of the architecture")
    expect(adr).not_to include("Runtime.instance.spawn(name:")
    expect(adr).not_to include("BlockingAdapterPool")
  end

  it "documents TaskResult settlement and waiter-local timeout without Thread#raise" do
    adr = File.read(
      File.expand_path("../../docs/decisions/010-cooperative-first-concurrency.md", __dir__)
    )
    cancellation = adr
      .split("## Timeout and cancellation", 2)
      .fetch(1)
      .split("## CPU-bound work", 2)
      .first

    expect(cancellation).to include("settles the caller-facing TaskResult")
    expect(cancellation).to include("worker may continue")
    expect(cancellation).to include("`TaskResult#wait_result(timeout:)`")
    expect(cancellation).to match(/does\s+not settle the TaskResult/)
    expect(cancellation).to include("does not use `Thread#raise`")
    expect(cancellation).not_to include("wait_result(cancellation_token:")
  end

  it "keeps OffloadPool execution state private behind TaskResult completion" do
    source = File.read(
      File.expand_path("../../lib/phronomy/engine/concurrency/offload_pool.rb", __dir__)
    )

    expect(source).to include("class Operation")
    expect(source).to include("private_constant :Operation")
    # ACS-16 replaced TaskResult.deferred with the private PhysicalCompletionTask subclass.
    expect(source).to include("@task = Phronomy::Concurrency::PhysicalCompletionTask.deferred")
    expect(source).not_to include("class PendingOperation")
  end

  it "keeps FSMSession identity owned by FSMSession and out of Agent/Tool contexts" do
    fsm = File.read(
      File.expand_path("../../lib/phronomy/engine/fsm_session.rb", __dir__)
    )
    agent = File.read(
      File.expand_path("../../lib/phronomy/agent/execution/agent_invocation.rb", __dir__)
    )
    tool = File.read(
      File.expand_path("../../lib/phronomy/agent/tool_execution/tool_invocation.rb", __dir__)
    )

    expect(fsm).to include("SecureRandom.uuid.to_s.freeze")
    expect(fsm).to include("fsm_session_id")
    expect(agent).not_to include("attr_reader :id")
    expect(agent).not_to include(":session_id")
    expect(tool).not_to include("parent_agent_invocation_id")
    expect(tool).not_to include(":session_id")
  end

  it "keeps scheduling resources out of Execution submission" do
    root = File.expand_path("../..", __dir__)
    %w[
      lib/phronomy/execution/execution.rb
      lib/phronomy/invocation/blocking.rb
      lib/phronomy/invocation/execution_api.rb
      lib/phronomy/execution/retained_attempts.rb
      sig/phronomy/execution/execution.rbs
    ].each do |file|
      expect(File.read(File.join(root, file))).not_to match(/\b(?:Runtime|OffloadPool|on_full|pool_name|queue_size|_ExecutionRuntime|_ExecutionPool)\b/)
    end
  end

  it "keeps invocation policies and action-specific errors out of shared controls and types" do
    root = File.expand_path("../..", __dir__)
    paths = Dir[File.join(root, "{lib,sig}/phronomy/execution/**/*.{rb,rbs}")]
    expect(paths).not_to be_empty
    paths.each do |file|
      expect(File.read(file)).not_to match(
        /\b(?:InvocationContext|approval_policy|redaction_policy|token_budget|user_id|WorkerInputRestricted|InvalidAsync\w+ActionError)\b/
      )
    end
  end

  it "keeps VectorStore and Embeddings contracts and implementations independent of execution" do
    %w[vector_store embeddings].each do |feature|
      paths = Dir[File.expand_path("../../lib/phronomy/#{feature}/*.rb", __dir__)] +
        Dir[File.expand_path("../../lib/phronomy/#{feature}/backends/*.rb", __dir__)]
      paths.each do |path|
        source = File.read(path)
        expect(source).not_to include("Phronomy::Runtime", "AsyncBackend", "AsyncClient.new", "Phronomy::Execution.submit(pool: pool")
        expect(source).not_to match(/def \w+_async/)
      end
      client = File.read(File.expand_path("../../lib/phronomy/#{feature}/async/async_client.rb", __dir__))
      expect(client).to include("Phronomy::Execution.submit(admission: :immediate", "@pool.submit", "on_full: :raise", "@return [Phronomy::TaskResult]")
      expect(client).not_to include("RubyLLM", "InMemory", "Phronomy::Agent", "Phronomy.configuration")
    end
  end

  it "keeps Storage and ContentStore contracts and implementations synchronous" do
    %w[storage content_store].each do |feature|
      paths = Dir[File.expand_path("../../lib/phronomy/#{feature}/*.rb", __dir__)] +
        Dir[File.expand_path("../../lib/phronomy/#{feature}/backends/*.rb", __dir__)]
      paths.each do |path|
        source = File.read(path)
        expect(source).not_to include("Phronomy::Runtime", "AsyncClient", "Phronomy::Execution.submit(pool: pool")
        expect(source).not_to match(/def \w+_async/)
      end
    end
    client = File.read(File.expand_path("../../lib/phronomy/storage/async/async_client.rb", __dir__))
    expect(client).not_to include("Backends::", "Phronomy::Agent", "Phronomy::Workflow", "Phronomy::Persistence")
  end

  it "keeps LLM contracts and implementations independent of the execution client" do
    paths = %w[llm_adapter/base.rb llm_adapter/backends/ruby_llm.rb]
    paths.each do |path|
      source = File.read(File.expand_path("../../lib/phronomy/#{path}", __dir__))
      expect(source).not_to match(/def (complete_async|stream_async)/)
      expect(source).not_to include("Phronomy::Runtime", "Phronomy::Execution.submit(pool: pool", "AsyncClient.new")
    end

    client = File.read(File.expand_path("../../lib/phronomy/llm_adapter/async/async_client.rb", __dir__))
    expect(client).to match(/# @api private\n\s+class AsyncClient/)
    expect(client).to include("@submitter.submit", "admission: :immediate", "pool.submit", "on_full: :raise")
    expect(client).not_to include("RubyLLM", "Phronomy::Agent", "Phronomy.configuration")
  end

  it "documents cumulative and active abandoned-worker metrics separately" do
    adr = File.read(
      File.expand_path("../../docs/decisions/010-cooperative-first-concurrency.md", __dir__)
    )

    expect(adr).to include("offload_pool_abandoned_total")
    expect(adr).to include("offload_pool_abandoned_active")
    expect(adr).to include("cumulative")
    expect(adr).to include("current-state")
  end

  it "keeps ADR-008 historical text but uses current terminology in its superseding decision" do
    adr = File.read(
      File.expand_path("../../docs/decisions/008-orchestrator-uses-os-threads.md", __dir__)
    )
    current_guidance = adr.split("## Superseding decision", 2).fetch(1)

    expect(adr).to include("one OS\nThread per `dispatch_parallel` child")
    expect(current_guidance).to include("OffloadPool")
    expect(current_guidance).not_to include("BlockingAdapterPool")
  end

  it "keeps the Unreleased changelog migration direction correct" do
    changelog = File.read(File.expand_path("../../CHANGELOG.md", __dir__))
    released = changelog
      .split("## [0.23.0]", 2)
      .fetch(1)
      .split("## [0.16.0]", 2)
      .first
    offload = released
      .split("### OffloadPool execution model", 2)
      .fetch(1)
      .split("### EventLoop-first runtime cleanup", 2)
      .first

    changed = offload.split("#### Changed", 2).fetch(1).split("#### Removed", 2).first
    removed = offload.split("#### Removed", 2).fetch(1)

    expect(changed).to include("`BlockingAdapterPool`")
    expect(changed).to include("`OffloadPool`")
    expect(changed).to include("`Runtime#blocking_io`")
    expect(changed).to include("`Runtime#offload`")
    expect(changed).to include("`offload_pool_abandoned_total`")
    expect(changed).to include("`offload_pool_abandoned_active`")
    expect(changed).not_to include("Renamed `OffloadPool` to `OffloadPool`")

    expect(removed).to include("`:blocking_io`")
    expect(removed).to include("`:cpu_bound`")
    expect(removed).to include("`:external_process`")
    expect(removed).to include("`Runtime#blocking_io`")
    expect(removed).to include("`blocking_io_pool_size`")
    expect(removed).to include("`blocking_io_queue_size`")
    expect(removed).to include("`PendingOperation#blocking_wait`")
    expect(removed).to include("`cancellation_token:`")
    expect(removed).not_to include("`Runtime#offload`")
    expect(removed).not_to include("`offload_pool_size`")
    expect(removed).not_to include("`offload_queue_size`")
  end

  it "keeps long-form documentation and historical changelog out of the entry files" do
    root = File.expand_path("../..", __dir__)
    readme = File.read(File.join(root, "README.md"))
    changelog = File.read(File.join(root, "CHANGELOG.md"))
    archive = File.read(File.join(root, "docs/changelog/0.14-and-earlier.md"))

    expect(readme).to include("docs/getting-started.md")
    expect(readme).to include("docs/features.md")
    expect(readme).to include("docs/runtime-and-concurrency.md")
    expect(readme).to include("docs/migrations/0.15.md")
    expect(readme).to include("docs/migrations/0.16.md")

    expect(changelog).to include("docs/changelog/0.14-and-earlier.md")
    expect(changelog).to include("## [Unreleased]")
    expect(changelog).to include("## [0.16.0]")
    expect(changelog).not_to include("## [0.14.0]")

    expect(archive).to include("## [0.14.0]")
    expect(archive).to include("## [0.2.0]")
  end

  it "does not create per-child Threads in the dispatch_parallel benchmark" do
    benchmark = File.read(File.expand_path("../../benchmark/bench_regression.rb", __dir__))
    dispatch_section = benchmark
      .split("Target 4: Orchestrator#dispatch_parallel", 2)
      .fetch(1)
      .split("Target 5: CancellationToken#cancelled?", 2)
      .first

    expect(dispatch_section).not_to include("Thread.new")
  end
  it "keeps architecture documentation in the canonical current/archive lifecycle" do
    root = File.expand_path("../..", __dir__)

    expect(File).to exist(File.join(root, "docs/architecture.md"))
    expect(File).to exist(File.join(root, "docs/architecture/context-management.md"))
    expect(File).to exist(File.join(root, "docs/architecture/security-boundaries.md"))
    expect(File).to exist(File.join(root, "docs/architecture/tracing.md"))
    expect(File).to exist(File.join(root, "docs/architecture/multi-agent-handoff.md"))
    expect(File).to exist(File.join(root, "docs/architecture/persistence.md"))
    expect(Dir.glob(File.join(root, "spec/design/**/*"), File::FNM_DOTMATCH)).to eq([])
  end
end
