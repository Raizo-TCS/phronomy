# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"
require "ripper"

RSpec.describe "Responsibility-based source layout" do
  let(:project_root) { File.expand_path("../..", __dir__) }
  let(:library_root) { File.join(project_root, "lib/phronomy") }

  def isolated_ruby(source)
    Open3.capture3(
      {"RUBYOPT" => nil, "RUBYLIB" => nil, "COVERAGE" => nil},
      RbConfig.ruby, "-rbundler/setup", "-I#{File.join(project_root, "lib")}",
      "-e", source, chdir: project_root
    )
  end

  it "reserves the direct root for the version and documented namespace loading files" do
    expect(Dir.glob(File.join(library_root, "*.rb")).map { |path| File.basename(path) })
      .to contain_exactly(
        "filter.rb", "llm_adapter.rb", "output_parser.rb", "testing.rb",
        "tool.rb", "tracing.rb", "vector_store.rb", "version.rb"
      )

    Dir.glob(File.join(library_root, "*.rb")).each do |path|
      syntax = Ripper.sexp(File.read(path))
      expect(syntax).not_to be_nil
      # Namespace files cannot regain method bodies or executable class implementations.
      expect(syntax.flatten).not_to include(:def, :defs, :class)
    end
  end

  it "forbids implementation files from requiring the application entry point" do
    entry = File.join(project_root, "lib/phronomy.rb")
    # This is an existing, separately documented public test-suite entry point
    # for external backend authors, excluded from production autoloading.
    public_test_entry = File.join(library_root, "testing/persistence_contract.rb")
    implementation_files = Dir.glob(File.join(library_root, "**/*.rb")) - [public_test_entry]
    offenders = implementation_files.flat_map do |path|
      File.read(path).scan(/^\s*(require(?:_relative)?)\s*(?:\(\s*)?["']([^"']+)["']/).filter_map do |kind, target|
        base = (kind == "require_relative") ? File.dirname(path) : File.join(project_root, "lib")
        resolved = File.expand_path(target.delete_suffix(".rb") + ".rb", base)
        path if resolved == entry
      end
    end

    expect(offenders).to be_empty
  end

  it "loads common values and exceptions without initializing feature implementations" do
    stdout, stderr, status = isolated_ruby(<<~RUBY)
      require "phronomy/common/configuration_error"
      require "phronomy/common/values/immutable"
      # Bundler reads the gemspec's version file before executing this process.
      expected = %i[VERSION Error ConfigurationError CanonicalJSON Values]
      abort "feature initialized by common definitions" unless Phronomy.constants(false).sort == expected.sort
      abort "incorrect exception hierarchy" unless Phronomy::ConfigurationError.superclass == Phronomy::Error
      abort "RSpec loaded by production definitions" if defined?(RSpec)

      opaque = Object.new
      original = { ["key"] => ["value", opaque] }
      copy = Phronomy::Values::Immutable.copy(original)
      abort "mutable common value" unless copy.frozen? && copy.keys.first.frozen? && copy.values.first.frozen?
      abort "string alias retained" if copy.values.first.first.equal?(original.values.first.first)
      abort "opaque value identity lost" unless copy.values.first.last.equal?(opaque)
      abort "input mutated" if original.frozen? || original.values.first.frozen?
      abort "JSON normalization changed" unless Phronomy::CanonicalJSON.dump({"b" => 2, "a" => 1}) == '{"a":1,"b":2}'
    RUBY

    expect(status).to be_success, -> { "stdout:\n#{stdout}\nstderr:\n#{stderr}" }
  end

  it "loads execution vocabulary alone and preserves its identity during eager application loading" do
    stdout, stderr, status = isolated_ruby(<<~RUBY)
      require "phronomy/execution/runnable"
      require "phronomy/execution/invocation_context"
      require "phronomy/engine/fsm_protocol"
      require "phronomy/execution/cancellation_error"
      require "phronomy/execution/concurrency/cancellation_token"
      marker = Phronomy::Concurrency::WorkerInputRestricted
      token_class = Phronomy::Concurrency::CancellationToken
      token = token_class.new
      delivered = false
      token.on_cancel { raise "observer failed" }
      token.on_cancel { delivered = true }
      token.cancel!
      abort "cancellation callback skipped" unless delivered
      abort "cancellation changed" unless token.cancelled?
      abort "settings eagerly loaded" if Phronomy.const_defined?(:RuntimeSettings, false)
      abort "runtime eagerly loaded" if Phronomy.const_defined?(:Runtime, false)
      abort "service eagerly loaded" if Phronomy.const_defined?(:TaskResult, false)
      require "phronomy"
      Zeitwerk::Loader.eager_load_all
      abort "marker identity changed" unless Phronomy::Concurrency::WorkerInputRestricted.equal?(marker)
      abort "token identity changed" unless Phronomy::Concurrency::CancellationToken.equal?(token_class)
      abort "unexpected namespace" if Phronomy.const_defined?(:ExecutionContract, false) || Phronomy.const_defined?(:ExecutionServices, false)
      abort "default Runtime started" if Phronomy::Runtime.default_if_initialized_for_test
      location = Phronomy.const_source_location(:TaskResult).first
      abort "service not moved" unless location.end_with?("/execution/task_result.rb")
      agent = Phronomy::Agent::Base.allocate
      agent.send(:_check_event_loop_reentrancy, :invoke, :invoke_async)
      abort "guard started Runtime" if Phronomy::Runtime.default_if_initialized_for_test
    RUBY
    expect(status).to be_success, -> { "stdout:\n#{stdout}\nstderr:\n#{stderr}" }
  end

  it "isolates result notifications before the application installs a reporter" do
    stdout, stderr, status = isolated_ruby(<<~RUBY)
      require "phronomy/execution/task_result"
      require "phronomy/execution/concurrency/physical_completion_task"
      delivered = []
      task = Phronomy::Concurrency::PhysicalCompletionTask.deferred
      task.on_complete { raise "result observer failed" }
      task.on_complete { |value, _| delivered << value }
      task.on_physical_complete { raise "worker observer failed" }
      task.on_physical_complete { delivered << :finished }
      task.complete(42)
      task.mark_physical_complete!
      abort "notifications changed" unless delivered == [42, :finished]
      abort "settings eagerly loaded" if Phronomy.const_defined?(:RuntimeSettings, false)
    RUBY
    expect(status).to be_success, -> { "stdout:\n#{stdout}\nstderr:\n#{stderr}" }
  end

  it "keeps concrete defaults and Runtime coordination outside configuration definitions" do
    configuration_files = Dir.glob(File.join(library_root, "configuration/**/*.rb"))
    concrete_references = configuration_files.select do |path|
      Ripper.lex(File.read(path)).any? do |_, type, token, _|
        type == :on_const && %w[Runtime LLMAdapter Tracing].include?(token)
      end
    end
    expect(concrete_references).to be_empty

    stdout, stderr, status = isolated_ruby(<<~RUBY)
      Dir.glob("lib/phronomy/configuration/**/*.rb").sort.each { |path| require File.expand_path(path) }
      abort "Runtime lifecycle exposed by configuration" if Phronomy.respond_to?(:reset_runtime!)
      unexpected = $LOADED_FEATURES.grep(%r{/phronomy/(engine|runtime_composition|llm_adapter|tracing)/})
      abort "Feature implementation loaded by configuration: \#{unexpected.inspect}" unless unexpected.empty?

      require "phronomy"
      abort "application lifecycle API missing" unless Phronomy.respond_to?(:reset_runtime!)
      abort "configuration API missing" unless Phronomy.respond_to?(:configuration)
      Zeitwerk::Loader.eager_load_all
      abort "unexpected public composition namespace" if Phronomy.const_defined?(:RuntimeComposition, false)
    RUBY

    expect(status).to be_success, -> { "stdout:\n#{stdout}\nstderr:\n#{stderr}" }
  end

  it "loads the LLM SPI without its implementations or Engine" do
    stdout, stderr, status = isolated_ruby(<<~RUBY)
      require "phronomy/llm_adapter/base"
      abort "async methods in SPI" unless Phronomy::LLMAdapter::Base.public_instance_methods(false).sort == %i[complete identity input_budget stream]
      abort "Engine initialized by SPI" if Phronomy.const_defined?(:Runtime, false)
      abort "implementation initialized by SPI" if Phronomy::LLMAdapter.const_defined?(:RubyLLM, false)
      abort "client initialized by SPI" if Phronomy::LLMAdapter.const_defined?(:AsyncClient, false)

      require "phronomy"
      Zeitwerk::Loader.eager_load_all
      abort "RubyLLM constant moved" unless Phronomy::LLMAdapter::RubyLLM.superclass == Phronomy::LLMAdapter::Base
      Phronomy::LLMAdapter::AsyncClient.new(adapter: Phronomy::LLMAdapter::RubyLLM.new)
      abort "client construction started Runtime" if Phronomy::Runtime.default_if_initialized_for_test
      abort "unexpected Async namespace" if Phronomy.const_defined?(:Async, false)
      abort "unexpected nested namespaces" if Phronomy::LLMAdapter.const_defined?(:Async, false) || Phronomy::LLMAdapter.const_defined?(:Backends, false)
    RUBY

    expect(status).to be_success, -> { "stdout:\n#{stdout}\nstderr:\n#{stderr}" }
  end

  it "keeps concrete ownership registries and their exception contracts outside Runtime" do
    paths = [File.join(library_root, "engine/runtime.rb"),
      *Dir.glob(File.join(library_root, "engine/runtime/**/*.rb"))]
    paths.each do |path|
      constants = Ripper.lex(File.read(path)).filter_map do |_, type, token, _|
        token if type == :on_const
      end
      expect(constants).not_to include("Agent", "MultiAgent", "Storage",
        "OwnershipRegistry", "AgentOwnershipRegistry", "TeamOwnershipRegistry", "AgentAlreadyExistsError")
    end

    stdout, stderr, status = isolated_ruby(<<~RUBY)
      require "phronomy"
      # The application entry already installs Agent extensions. Inspect only
      # additional loading caused by construction/shutdown of an unused Runtime.
      before = $LOADED_FEATURES.dup
      runtime = Phronomy::Runtime.new
      abort "cleanup failed" unless runtime.shutdown.cleanup_complete?
      loaded = ($LOADED_FEATURES - before).grep(%r{/phronomy/(agent|multi_agent|storage)/})
      abort "Runtime loaded feature definitions: \#{loaded.inspect}" unless loaded.empty?
      abort "old Agent registry alias" if Phronomy::Runtime.const_defined?(:AgentOwnershipRegistry, false)
      abort "old Team registry alias" if Phronomy::Runtime.const_defined?(:TeamOwnershipRegistry, false)
    RUBY
    expect(status).to be_success, -> { "stdout:\n#{stdout}\nstderr:\n#{stderr}" }
  end

  it "constructs neutral runtime settings without loading application configuration" do
    stdout, stderr, status = isolated_ruby(<<~RUBY)
      require "phronomy/configuration/runtime_settings"
      settings = Phronomy::RuntimeSettings.new
      abort "Tool or Tracing settings leaked" if settings.respond_to?(:tool_result_max_size) || settings.respond_to?(:tracer) || settings.respond_to?(:trace_pii)
      abort "default pool settings changed" unless settings.offload_pool_size == 10 && settings.offload_queue_size == 100
      abort "application setting leaked" if settings.respond_to?(:llm_adapter) || settings.respond_to?(:before_llm_input)
      unexpected = $LOADED_FEATURES.grep(%r{/phronomy/(engine|runtime_composition|agent|llm_adapter|tracing)/})
      abort "feature implementation loaded: \#{unexpected.inspect}" unless unexpected.empty?
      begin
        Phronomy::RuntimeSettings.current
        abort "missing provider accepted"
      rescue Phronomy::ConfigurationError
      end
      begin
        Phronomy::RuntimeSettings.install_provider
        abort "missing provider block accepted"
      rescue ArgumentError
      end
      Phronomy::RuntimeSettings.install_provider { Object.new }
      begin
        Phronomy::RuntimeSettings.current
        abort "application object accepted as runtime settings"
      rescue Phronomy::ConfigurationError
      end
      Phronomy::RuntimeSettings.install_provider { settings }
      abort "bound settings identity changed" unless Phronomy::RuntimeSettings.current.equal?(settings)
    RUBY
    expect(status).to be_success, -> { "stdout:\n#{stdout}\nstderr:\n#{stderr}" }
  end

  {"tool" => ["Tool", ""], "tracing" => ["Tracing", "tracer: nil"]}.each do |directory, (namespace, arguments)|
    it "loads #{namespace} settings without composition, a backend or execution resources" do
      stdout, stderr, status = isolated_ruby(<<~RUBY)
        require "phronomy/#{directory}/settings"
        settings_class = Phronomy::#{namespace}::Settings
        settings = settings_class.new(#{arguments})
        unexpected = $LOADED_FEATURES.grep(%r{/phronomy/(engine|runtime_composition|agent|llm_adapter|tracing|tool)/}).reject { |path| path.end_with?("/#{directory}/settings.rb") }
        abort "concrete implementation loaded: \#{unexpected.inspect}" unless unexpected.empty?
        begin
          settings_class.current
          abort "missing provider accepted"
        rescue Phronomy::ConfigurationError
        end
        begin
          settings_class.install_provider
          abort "missing block accepted"
        rescue ArgumentError
        end
        calls = 0
        settings_class.install_provider { calls += 1; settings }
        abort "provider evaluated during binding" unless calls == 0
        abort "settings identity changed" unless settings_class.current.equal?(settings)
        settings = settings_class.new(#{arguments})
        abort "stale settings cached" unless settings_class.current.equal?(settings) && calls == 2
        settings_class.install_provider { Object.new }
        begin
          settings_class.current
          abort "application object accepted as domain settings"
        rescue Phronomy::ConfigurationError
        end
      RUBY
      expect(status).to be_success, -> { "stdout:\n#{stdout}\nstderr:\n#{stderr}" }
    end
  end

  it "constructs application configuration using supplied factories without concrete feature implementations" do
    stdout, stderr, status = isolated_ruby(<<~RUBY)
      require "phronomy/runtime_composition/configuration"
      calls = []
      Phronomy::Configuration.install_default_factories(
        tracer: -> { calls << :tracer; Object.new },
        llm_adapter: -> { calls << :llm_adapter; Object.new }
      )
      abort "factories called during binding" unless calls.empty?
      first = Phronomy::Configuration.new
      second = Class.new(Phronomy::Configuration).new
      abort "factory order or count changed" unless calls == [:tracer, :llm_adapter, :tracer, :llm_adapter]
      abort "tracer shared across configurations" if first.tracer.equal?(second.tracer)
      abort "adapter shared across configurations" if first.llm_adapter.equal?(second.llm_adapter)
      abort "scalar defaults changed" unless first.recursion_limit == 25 && second.trace_pii == false
      unexpected = $LOADED_FEATURES.grep(%r{/phronomy/(engine|llm_adapter|tracing)/}).reject { |path| path.end_with?("/tracing/settings.rb") }
      abort "feature implementation loaded: \#{unexpected.inspect}" unless unexpected.empty?
    RUBY

    expect(status).to be_success, -> { "stdout:\n#{stdout}\nstderr:\n#{stderr}" }
  end

  it "binds defaults without creating global settings or starting the default Runtime" do
    stdout, stderr, status = isolated_ruby(<<~RUBY)
      require "phronomy"
      abort "global settings created during require" if Phronomy.instance_variable_get(:@configuration)
      abort "Runtime started during require" if Phronomy::Runtime.default_if_initialized_for_test
      config = Phronomy::Configuration.new
      abort "default adapter changed" unless config.llm_adapter.instance_of?(Phronomy::LLMAdapter::RubyLLM)
      abort "default tracer changed" unless config.tracer.instance_of?(Phronomy::Tracing::NullTracer)
      abort "standalone settings installed globally" if Phronomy.instance_variable_get(:@configuration)
      require "phronomy"
      Zeitwerk::Loader.eager_load_all
      abort "global settings created by eager loading" if Phronomy.instance_variable_get(:@configuration)
      abort "Runtime started by configuration or eager loading" if Phronomy::Runtime.default_if_initialized_for_test
      Phronomy.with_configuration do |scoped|
        scoped.offload_pool_size = 2
        scoped.tool_result_max_size = 7
        scoped.trace_pii = true
        abort "first scoped settings not visible" unless Phronomy::RuntimeSettings.current.offload_pool_size == 2
        abort "Tool settings not visible" unless Phronomy::Tool::Settings.current.max_result_size == 7
        abort "Tracing settings not visible" unless Phronomy::Tracing::Settings.current.trace_pii
      end
      abort "first scope did not restore the uninitialized state" if Phronomy.instance_variable_get(:@configuration)
      abort "lazy provider retained expired scoped settings" unless Phronomy::RuntimeSettings.current.offload_pool_size == 10
      abort "Tool scope not restored" unless Phronomy::Tool::Settings.current.max_result_size.nil?
      abort "Tracing scope not restored" unless Phronomy::Tracing::Settings.current.trace_pii == false
      Phronomy.reset_configuration!
      Phronomy.with_configuration do |scoped|
        scoped.default_model = "scoped"
        scoped.recursion_limit = 3
        abort "Agent values not visible" unless Phronomy::Agent::Settings.current.default_model == "scoped"
        abort "Workflow values not visible" unless Phronomy::WorkflowSettings.current.recursion_limit == 3
        abort "unexpected MultiAgent fallback" unless Phronomy::MultiAgent::Store.configured.nil?
      end
      abort "Agent scope not restored" unless Phronomy::Agent::Settings.current.default_model.nil?
      abort "Workflow scope not restored" unless Phronomy::WorkflowSettings.current.recursion_limit == 25
      abort "reading settings started Runtime" if Phronomy::Runtime.default_if_initialized_for_test
    RUBY

    expect(status).to be_success, -> { "stdout:\n#{stdout}\nstderr:\n#{stderr}" }
  end

  [
    "Phronomy::MultiAgent::SharedState",
    "Phronomy::WorkflowPhaseMachineBuilder",
    "Phronomy::Workflow::Persistence::Codec",
    "Phronomy::Context::ContextPolicy",
    "Phronomy::Agent",
    "Phronomy::Persistence",
    "Phronomy::AgentBusyError"
  ].each do |first_constant|
    it "preserves public identities and lifecycle extensions when #{first_constant} is accessed first" do
      stdout, stderr, status = isolated_ruby(<<~RUBY)
        require "phronomy/common/configuration_error"
        require "phronomy/common/values/immutable"
        previous_error = Phronomy::Error
        previous_values = Phronomy::Values::Immutable
        require "phronomy"
        #{first_constant}

        names = %w[Workflow WorkflowContext WorkflowRunner Agent Persistence Execution Event LLMAdapter::TokenUsage]
        originals = names.to_h { |name| [name, Phronomy.const_get(name)] }
        abort "Workflow ceased to be a class" unless Phronomy::Workflow.is_a?(Class)
        abort "Agent ceased to be a module" unless Phronomy::Agent.instance_of?(Module)
        abort "Workflow terminal save has another owner" unless Phronomy::WorkflowRunner.instance_method(:begin_terminal_persistence_on_event_loop).owner.equal?(Phronomy::WorkflowRunner)
        abort "Workflow recovery override remains" if Phronomy.const_defined?(:WorkflowRecovery, false)
        abort "Agent event extension missing" unless Phronomy::Agent::Base.ancestors.count(Phronomy::Agent::AsyncEventApi) == 1
        abort "common error replaced" unless Phronomy::Error.equal?(previous_error)
        abort "common values replaced" unless Phronomy::Values::Immutable.equal?(previous_values)
        abort "RSpec loaded during normal require" if defined?(RSpec)

        2.times { Zeitwerk::Loader.eager_load_all }
        originals.each do |name, original|
          current = Phronomy.const_get(name)
          abort "identity changed for \#{name}" unless current.equal?(original)
          abort "canonical name changed for \#{name}" unless current.name == "Phronomy::\#{name}"
        end
        abort "RSpec loaded during eager load" if defined?(RSpec)
      RUBY

      expect(status).to be_success, -> { "stdout:\n#{stdout}\nstderr:\n#{stderr}" }
    end
  end

  it "loads synchronous vector backends without loading the execution engine or clients" do
    stdout, stderr, status = isolated_ruby(<<~RUBY)
      require "phronomy"
      before = $LOADED_FEATURES.dup
      stores = [Phronomy::VectorStore::Base, Phronomy::VectorStore::InMemory,
        Phronomy::VectorStore::Pgvector, Phronomy::VectorStore::RedisSearch]
      embeddings = [Phronomy::Embeddings::Base,
        Phronomy::Embeddings::RubyLLMEmbeddings]
      loaded = $LOADED_FEATURES - before
      abort "engine loaded by synchronous contracts" if loaded.any? { |p| p.include?("/phronomy/engine/") || p.end_with?("/phronomy/engine/runtime.rb") }
      abort "client loaded by synchronous contracts" if loaded.any? { |p| p.include?("/vector_store/") && p.end_with?("/async/async_client.rb") }
      stores.each { |c| abort "old async receiver remains" if c.method_defined?(:search_async) }
      embeddings.each { |c| abort "old async receiver remains" if c.method_defined?(:embed_async) }
      abort "old async mixin remains" if Phronomy::VectorStore.const_defined?(:AsyncBackend, false)
    RUBY
    expect(status).to be_success, -> { "stdout:\n#{stdout}\nstderr:\n#{stderr}" }
  end

  %w[Phronomy::VectorStore::AsyncClient Phronomy::Embeddings::AsyncClient].each do |first_constant|
    it "preserves feature namespaces and backend identities with #{first_constant} loaded first" do
      stdout, stderr, status = isolated_ruby(<<~RUBY)
        require "phronomy"
        #{first_constant}
        names = %w[Phronomy::VectorStore::Base Phronomy::VectorStore::InMemory
          Phronomy::VectorStore::Pgvector Phronomy::VectorStore::RedisSearch
          Phronomy::Embeddings::Base Phronomy::Embeddings::RubyLLMEmbeddings
          Phronomy::VectorStore::AsyncClient Phronomy::Embeddings::AsyncClient]
        originals = names.to_h { |name| [name, Object.const_get(name)] }
        2.times { Zeitwerk::Loader.eager_load_all }
        originals.each { |name, value| abort "constant replaced: \#{name}" unless value.equal?(Object.const_get(name)) && value.name == name }
        [Phronomy::VectorStore, Phronomy::Embeddings].each do |owner|
          abort "unexpected grouping namespace" if owner.const_defined?(:Async, false) || owner.const_defined?(:Backends, false)
        end
        abort "Runtime started by loading" if Phronomy::Runtime.default_if_initialized_for_test
      RUBY
      expect(status).to be_success, -> { "stdout:\n#{stdout}\nstderr:\n#{stderr}" }
    end
  end

  it "loads SharedState from MultiAgent without retaining an Agent coordination alias" do
    stdout, stderr, status = isolated_ruby(<<~RUBY)
      require "phronomy"
      owner = Phronomy::MultiAgent::SharedState
      store = owner::KnowledgeStore
      abort "incorrect coordinator identity" unless owner.name == "Phronomy::MultiAgent::SharedState"
      abort "incorrect store identity" unless store.name == "Phronomy::MultiAgent::SharedState::KnowledgeStore"
      abort "old SharedState alias" if Phronomy::Agent.const_defined?(:SharedState, false)
      abort "Runtime started during loading" if Phronomy::Runtime.default_if_initialized_for_test
      loaded = $LOADED_FEATURES.grep(%r{/phronomy/(agent|multi_agent)/shared_state.rb$})
      abort "incorrect implementation ownership" unless loaded.size == 1 && loaded.first.end_with?("/multi_agent/shared_state.rb")
      abort "invocation API changed" unless owner.instance_method(:invoke).parameters == [[:req, :input], [:key, :config]]
      2.times { Zeitwerk::Loader.eager_load_all }
      abort "coordinator redefined" unless owner.equal?(Phronomy::MultiAgent::SharedState)
      abort "store redefined" unless store.equal?(owner::KnowledgeStore)
      abort "old alias installed during eager load" if Phronomy::Agent.const_defined?(:SharedState, false)
      abort "Runtime started during eager load" if Phronomy::Runtime.default_if_initialized_for_test
    RUBY

    expect(status).to be_success, -> { "stdout:\n#{stdout}\nstderr:\n#{stderr}" }
  end
end
