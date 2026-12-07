# frozen_string_literal: true

require_relative "../execution/concurrency/worker_input_restricted"

require "securerandom"
require_relative "filterable"
require_relative "before_llm_input"

module Phronomy
  module Agent
    # Base class for all Phronomy agents.
    #
    # Subclass this to create a conversational agent powered by an LLM.
    # DSL class methods configure the model, instructions, tools,
    # and execution hooks. Instance methods handle invocation.
    #
    # @example Minimal agent
    #   class GreetingAgent < Phronomy::Agent::Base
    #     agent_definition id: "greeting-agent", version: 1
    #     model "gpt-4o-mini"
    #     instructions "You are a friendly greeter."
    #   end
    #   result = GreetingAgent.new.invoke("Hello!")
    #   puts result[:output]
    #
    # @example Agent with tools
    #   class ResearchAgent < Phronomy::Agent::Base
    #     agent_definition id: "research-agent", version: 1
    #     model "gpt-4o"
    #     instructions "You are a research assistant."
    #     tools(WebSearchTool => nil, CalculatorTool => nil)
    #     max_iterations 15
    #   end
    class Base
      include Phronomy::Concurrency::WorkerInputRestricted

      include Phronomy::Runnable
      include Filterable
      include BeforeLLMInput

      APPROVAL_CONFIGURATION_INIT_MUTEX = Mutex.new
      private_constant :APPROVAL_CONFIGURATION_INIT_MUTEX

      class << self
        def model(name = nil)
          if name
            @model = name
          else
            @model || Phronomy::Agent::Settings.current.default_model
          end
        end

        def instructions(text = nil, &block)
          if text || block_given?
            @instructions = text || block
          else
            return @instructions if instance_variable_defined?(:@instructions)
            superclass.respond_to?(:instructions) ? superclass.instructions : nil
          end
        end

        def tools(definitions = nil)
          if definitions.nil?
            return @tools if instance_variable_defined?(:@tools)
            return superclass.respond_to?(:tools) ? superclass.tools : []
          end

          unless definitions.is_a?(Hash)
            raise ArgumentError,
              "tools expects a Hash of ToolClass => alias_or_nil"
          end

          @tools = definitions.keys
          @tool_aliases = definitions.transform_values { |value| value&.to_s }
            .reject { |_, value| value.nil? }
        end

        def tool_aliases
          own = @tool_aliases || {}
          return own if @tool_aliases_replace_inherited

          if superclass.respond_to?(:tool_aliases)
            superclass.tool_aliases.merge(own)
          else
            own
          end
        end

        # Derive an Agent definition with a complete replacement Tool map.
        # Phronomy authoring settings and filters are preserved; mutable filter
        # lists are independent, while configured callable instances are shared.
        # No Agent instance or Runtime resource is created by this factory.
        # @param definitions [Hash<Class, String, nil>] Tool classes and aliases
        # @param id [String] identity for the derived Agent definition
        # @param version [Integer] revision for the derived Agent definition
        # @return [Class<Phronomy::Agent::Base>]
        # @api public
        def with_tools(definitions, id:, version:)
          unless definitions.is_a?(Hash)
            raise ArgumentError, "with_tools expects a Hash of ToolClass => alias_or_nil"
          end

          derived = Class.new(self)
          derived.agent_definition(id: id, version: version)
          copy_authoring_settings_to(derived)
          copy_authoring_filters_to(derived)
          derived.tools(definitions)
          derived.instance_variable_set(:@tool_aliases_replace_inherited, true)
          derived
        end

        def provider(name = nil)
          if name
            @provider = name
          else
            return @provider if instance_variable_defined?(:@provider)
            superclass.respond_to?(:provider) ? superclass.provider : nil
          end
        end

        def temperature(val = nil)
          if val
            @temperature = val
          else
            @temperature
          end
        end

        # Maximum logical LLM calls per execution, including the first call.
        # Tool calls and SDK transport retries do not consume extra iterations.
        # The limit is captured at admission; zero admits no LLM call.
        def max_iterations(val = nil)
          if val
            @max_iterations = val
          else
            @max_iterations || 10
          end
        end

        def cache_instructions(enabled = nil)
          if enabled.nil?
            @cache_instructions
          else
            @cache_instructions = enabled
          end
        end

        def max_output_tokens(val = nil)
          if val.nil?
            @max_output_tokens
          else
            value = Integer(val)
            raise ArgumentError, "max_output_tokens must be positive" unless value.positive?
            @max_output_tokens = value
          end
        end

        # Binds one Application-constructed Phronomy::Context::ContextPolicy instance to this
        # Agent class. Policy binding is Application code/runtime wiring rather
        # than durable Agent state.
        def context_policy(*args)
          if args.empty?
            return @context_policy if instance_variable_defined?(:@context_policy)
            return superclass.context_policy if superclass.respond_to?(:context_policy)
            raise Phronomy::ConfigurationError, "Agent ContextPolicy has not been configured"
          end
          unless args.length == 1 && args.first.is_a?(Phronomy::Context::ContextPolicy)
            raise ArgumentError,
              "context_policy expects one Phronomy::Context::ContextPolicy instance"
          end

          @context_policy = args.first
        end

        def agent_definition(id: nil, version: nil)
          if !id.nil? || !version.nil?
            raise ArgumentError, "agent_definition requires version:" if version.nil?

            definition_id = id || name
            unless definition_id
              raise Phronomy::ConfigurationError,
                "anonymous Agent class must declare agent_definition id: ..., version: ..."
            end

            @agent_definition = {
              id: definition_id.to_s.freeze,
              version: Integer(version)
            }.freeze
          end
          return @agent_definition if @agent_definition

          raise Phronomy::ConfigurationError,
            "#{name || self} must declare agent_definition version: ..."
        end

        def create(
          agent_id: SecureRandom.uuid,
          context: nil,
          knowledge: [],
          retention: nil,
          persistence: nil,
          metadata: {},
          on_event: nil,
          &event_block
        )
          new(
            agent_id: agent_id,
            context: context,
            knowledge: knowledge,
            retention: retention,
            persistence: persistence,
            metadata: metadata,
            on_event: on_event,
            &event_block
          )
        end

        # Resolves one existing logical Agent. A live process-local owner wins
        # without a Persistence reload; otherwise the durable Agent is hydrated.
        def load(agent_id, persistence:, on_event: nil, execution_wiring: {}, &event_block)
          raise ArgumentError, "persistence is required" unless persistence
          if on_event && event_block
            raise ArgumentError, "Provide either on_event: or a block, not both"
          end

          key = agent_id.to_s
          raise ArgumentError, "agent_id must not be empty" if key.empty?

          listener_supplied = !on_event.nil? || !event_block.nil?
          materialized = false

          agent = OwnershipRegistry.current.load(key, expected_class: self) do |owner_runtime, before_install|
            materialized = true
            instance = __construct_owned_agent(
              owner_runtime,
              key,
              agent_id: key,
              persistence: persistence,
              load_existing: true,
              execution_wiring: execution_wiring,
              on_event: on_event,
              &event_block
            )
            Phronomy::Agent::RecoveryCoordinator.new(instance).recover_on_load!(&before_install)
            instance
          end

          unless agent.persistence.equal?(persistence)
            raise Phronomy::ConfigurationError,
              "Agent #{key.inspect} is already live with a different Persistence instance"
          end

          if !materialized && listener_supplied
            raise Phronomy::ConfigurationError,
              "Agent #{key.inspect} is already live; load cannot add, replace, or re-bind on_event"
          end

          agent
        end

        # Observe the original unconfirmed create or purge without replaying it.
        # Requires the same Store and concrete Agent definition in this Runtime.
        # Returns nil when there is no retained identity operation to observe.
        # @return [Symbol, nil] :committed, :not_committed, :superseded, :unknown, or nil
        # @api public
        def reconcile_identity(agent_id, persistence:)
          if Phronomy::WaitPolicy.blocking_forbidden?
            raise Phronomy::EventLoopReentrancyError, "Agent identity reconciliation requires an external thread"
          end
          OwnershipRegistry.existing_current&.reconcile_identity(agent_id, expected_class: self, persistence: persistence)
        end

        # Returns only the process-local live Agent owner. Does not access
        # Persistence and returns nil when this Runtime has no live owner.
        def get(agent_id)
          key = agent_id.to_s
          raise ArgumentError, "agent_id must not be empty" if key.empty?

          OwnershipRegistry.existing_current&.get(key, expected_class: self)
        end

        # Resolves the live Agent instance that currently owns execution_id in
        # this process. The Runtime returns only a read-only ownership view;
        # mutable Agent execution state remains EventLoop-owned.
        def live_for_execution(execution_id)
          owner = Phronomy::Agent::ExecutionRegistry.existing_current&.agent_execution_owner(execution_id)
          unless owner
            raise Phronomy::ExecutionRehydrationRequiredError,
              "no live execution owner for #{execution_id}; durable rehydration is required"
          end

          agent = owner.agent
          unless agent.is_a?(self)
            raise ArgumentError,
              "live execution #{execution_id} belongs to #{agent.class}, not #{self}"
          end

          agent
        end

        private

        def copy_authoring_settings_to(derived)
          settings = {
            model: model,
            provider: provider,
            instructions: instructions,
            context_policy: context_policy,
            temperature: temperature,
            max_iterations: max_iterations,
            cache_instructions: cache_instructions,
            max_output_tokens: max_output_tokens,
            before_llm_input: before_llm_input
          }
          settings.each do |name, value|
            derived.public_send(name, value) unless value.nil?
          end
          # These getters inherit by ivar presence. An explicit nil preserves
          # absence even if the source class is configured again later.
          %i[provider instructions].each do |name|
            derived.instance_variable_set(:"@#{name}", nil) if settings[name].nil?
          end
        end

        def copy_authoring_filters_to(derived)
          _class_input_filters.each { |filter| derived.input_filter(filter) }
          _class_output_filters.each { |filter| derived.output_filter(filter) }
          _class_tool_result_filters.each { |filter| derived.tool_result_filter(filter) }
        end

        def __construct_owned_agent(owner_runtime, reserved_agent_id, *args, identity_write: nil, **kwargs, &block)
          instance = allocate
          instance.send(:__prepare_runtime_owner!, owner_runtime, reserved_agent_id, identity_write: identity_write)
          instance.send(:initialize, *args, **kwargs, &block)
          instance
        end
      end

      # Bound at Agent construction; no execution may silently switch Runtime.
      # @api private
      def __execution_environment
        @_phronomy_runtime_owner || ExecutionEnvironment.current
      end

      # @api private
      def __execution_wiring
        @_phronomy_execution_wiring || {}.freeze
      end

      # Framework-owned idempotent Tool operations opt into exact replay.
      # @api private
      def __framework_tool_replayable?(_name) = false

      # @api private
      def __framework_call?(name)
        __framework_tool_replayable?(name) || Array(__execution_wiring[:phronomy_control_bindings]).any? { |binding| binding.tool_name == name }
      end

      # Runtime configuration only; no value returned here is serialized.
      # @api private
      def __invocation_config(config) = config

      def knowledge_snapshot
        __with_operation { persistence.knowledge_snapshot(agent_id: agent_id) }
      end

      # Listener inheritance is an explicit orchestration choice, not a private getter.
      def event_listener
        __with_operation(read_only: true) { _phronomy_event_listener }
      end

      attr_reader :agent_id, :persistence

      def initialize(
        agent_id: nil,
        context: nil,
        knowledge: [],
        retention: nil,
        persistence: nil,
        metadata: {},
        load_existing: false,
        execution_wiring: {},
        on_event: nil,
        &event_block
      )
        if on_event && event_block
          raise ArgumentError, "Provide either on_event: or a block, not both"
        end
        @_phronomy_event_listener = on_event || event_block
        @_phronomy_execution_wiring = execution_wiring.dup.freeze
        @initial_retention = retention
        if retention && retention.agent_id != agent_id.to_s
          raise ArgumentError, "retention must refer to the new Agent"
        end

        reserved_agent_id = @_phronomy_reserved_agent_id
        effective_agent_id = if agent_id.nil?
          reserved_agent_id || SecureRandom.uuid.to_s
        else
          agent_id.to_s
        end
        raise ArgumentError, "agent_id must not be empty" if effective_agent_id.empty?

        if @_phronomy_runtime_owner_state == :constructing
          unless reserved_agent_id == effective_agent_id
            raise Phronomy::Error,
              "Agent initializer changed reserved identity from " \
              "#{reserved_agent_id.inspect} to #{effective_agent_id.inspect}"
          end
          initialize_owned_state(
            agent_id: effective_agent_id,
            context: context,
            knowledge: knowledge,
            persistence: persistence,
            metadata: metadata,
            load_existing: load_existing
          )
          return
        end

        if load_existing
          raise ArgumentError,
            "load_existing: is an internal hydration option; use .load(agent_id, persistence:)"
        end

        begin
          OwnershipRegistry.current.create(effective_agent_id, expected_class: self.class) do |owner_runtime, write|
            __prepare_runtime_owner!(owner_runtime, effective_agent_id, identity_write: write)
            initialize_owned_state(
              agent_id: effective_agent_id,
              context: context,
              knowledge: knowledge,
              persistence: persistence,
              metadata: metadata,
              load_existing: false
            )
            self
          end
        rescue Phronomy::Persistence::ConflictError => error
          raise Phronomy::AgentAlreadyExistsError,
            "Agent #{effective_agent_id.inspect} already exists durably: #{error.message}"
        end
      end

      def agent_root
        __with_operation(read_only: true) do
          __assert_agent_accessible!
          @root
        end
      end

      def journal_projection
        __with_operation(read_only: true) do
          __assert_agent_accessible!
          Agent::JournalProjection.new(
            agent_root: @root,
            records: _journal_records_snapshot
          )
        end
      end

      def transcript
        __with_operation(read_only: true) do
          journal_projection.transcript_records
        end
      end

      # Materializes the current durable transcript as immutable Message values.
      # Application authorization and presentation filtering remain caller-owned.
      # @return [Array<LLMAdapter::Message>]
      # @api public
      def transcript_messages
        _check_event_loop_reentrancy(:transcript_messages, :transcript_messages_async)
        transcript_messages_async.wait_result
      end

      # Holds Agent ownership until the submitted read physically completes.
      # @return [TaskResult<Array<LLMAdapter::Message>>]
      # @api public
      def transcript_messages_async
        __with_operation(async: true, read_only: true) do
          __execution_environment.submit(admission: :immediate) do
            root, records = persistence.transaction do |tx|
              current = tx.agents.load(agent_id)
              [current, tx.journals.read(agent_id, limit: current.journal_position)]
            end
            RuntimeInput.new(agent: self, persistence: persistence)
              .materialize_transcript(root: root, records: records)
          end
        end
      end

      def clear_transcript!
        __with_operation do
          mutate_context!(:transcript_cleared) do |root|
            root.with(
              agent_revision: root.agent_revision + 1,
              context_revision: root.context_revision + 1,
              transcript_generation: root.transcript_generation + 1
            )
          end
        end
      end

      def clear_knowledge!
        __with_operation do
          mutate_context!(:knowledge_cleared) do |root|
            root.with(
              agent_revision: root.agent_revision + 1,
              context_revision: root.context_revision + 1
            )
          end
        end
      end

      def add_knowledge(content, metadata: {})
        __with_operation do
          __assert_live_agent!
          current = agent_root
          update = state_writer.add_knowledge(root: current, content: content, metadata: metadata)
          apply_state_update(update)
          self
        end
      end

      def reset_context!
        __with_operation do
          mutate_context!(:context_reset) do |root|
            root.with(
              agent_revision: root.agent_revision + 1,
              context_revision: root.context_revision + 1,
              transcript_generation: root.transcript_generation + 1
            )
          end
        end
      end

      def close!
        __with_operation do
          mutate_context!(:agent_closed, context_affecting: false) do |root|
            root.with(
              agent_revision: root.agent_revision + 1,
              lifecycle_status: :closed
            )
          end
        end
      end

      def purge!
        return true if @_phronomy_runtime_owner_state == :purged

        __assert_live_agent!
        runtime = @_phronomy_runtime_owner
        registry = OwnershipRegistry.for(runtime)
        write = IdentityWrite.new(agent_id: agent_id, kind: :purge, agent_class: self.class,
          generation: @_phronomy_identity_generation)
        Thread.handle_interrupt(Object => :never) do
          token = registry.begin_purge(self)
          disposition = :abort_purge
          begin
            if runtime.existing_registry&.agent_execution_admitted?(agent_id)
              raise Phronomy::AgentBusyError,
                "Agent #{agent_id.inspect} has a nonterminal top-level execution"
            end
            disposition = :leave_purge_uncertain
            Thread.handle_interrupt(Object => :immediate) { purge_durable_records!(write) }
            disposition = :complete_purge
          rescue Phronomy::AgentBusyError,
            Phronomy::Persistence::ConflictError,
            Phronomy::Persistence::NotFoundError,
            Phronomy::Persistence::SerializationError,
            ArgumentError
            disposition = :abort_purge unless write.prepared?
            raise
          ensure
            if disposition == :complete_purge || write.committed?
              registry.complete_purge(self, token)
            elsif write.rolled_back? || disposition == :abort_purge
              registry.abort_purge(self, token)
            else
              registry.leave_purge_uncertain(self, token, write: write)
            end
          end
        end
        true
      end

      # Runtime ownership lifecycle hooks. These are internal coordination
      # methods; application code must use new/create/load/get/purge!.
      private

      def purge_durable_records!(write)
        write.perform(persistence) do |tx|
          tx.executions.assert_idle!(agent_id)
          tx.guard_agent!(agent_id)
          unless tx.retentions.list(agent_id).empty?
            raise Phronomy::AgentBusyError, "Agent #{agent_id} is retained by durable coordination history"
          end
          tx.cancellations.delete_for_agent(agent_id)
          tx.journals.delete(agent_id)
          tx.executions.delete_for_agent(agent_id)
          tx.agents.delete(agent_id)
        end
      end

      # @api private
      def __prepare_runtime_owner!(runtime, reserved_agent_id, identity_write: nil)
        @_phronomy_runtime_owner = runtime
        @_phronomy_runtime_owner_state = :constructing
        @_phronomy_reserved_agent_id = reserved_agent_id.to_s.freeze
        @_phronomy_identity_write = identity_write
        self
      end

      # @api private
      def __bind_runtime_owner!(runtime)
        unless @_phronomy_runtime_owner.equal?(runtime) &&
            @_phronomy_runtime_owner_state == :constructing
          raise Phronomy::Error, "Agent Runtime ownership construction state is invalid"
        end
        @_phronomy_runtime_owner_state = :live
        remove_instance_variable(:@_phronomy_reserved_agent_id) if
          instance_variable_defined?(:@_phronomy_reserved_agent_id)
        self
      end

      # @api private
      def __mark_purging!(runtime)
        unless @_phronomy_runtime_owner.equal?(runtime) &&
            @_phronomy_runtime_owner_state == :live
          raise Phronomy::Error, "Agent Runtime ownership purge state is invalid"
        end
        @_phronomy_runtime_owner_state = :purging
        self
      end

      # @api private
      def __restore_live_after_purge_abort!(runtime)
        unless @_phronomy_runtime_owner.equal?(runtime) &&
            %i[purging recovery_required].include?(@_phronomy_runtime_owner_state)
          raise Phronomy::Error, "Agent Runtime ownership purge rollback state is invalid"
        end
        @_phronomy_runtime_owner_state = :live
        self
      end

      # @api private
      def __mark_ownership_recovery_required!(runtime)
        unless @_phronomy_runtime_owner.equal?(runtime) &&
            %i[constructing purging].include?(@_phronomy_runtime_owner_state)
          raise Phronomy::Error, "Agent Runtime ownership recovery state is invalid"
        end
        @_phronomy_runtime_owner_state = :recovery_required
        self
      end

      # @api private
      def __mark_purged!(runtime)
        unless @_phronomy_runtime_owner.equal?(runtime) &&
            %i[purging recovery_required].include?(@_phronomy_runtime_owner_state)
          raise Phronomy::Error, "Agent Runtime ownership purge completion state is invalid"
        end
        @root = nil
        @_phronomy_journal_records = [].freeze
        @_phronomy_runtime_owner_state = :purged
        self
      end

      # @api private
      def __release_runtime_owner!(runtime)
        return self if %i[purged unloaded].include?(@_phronomy_runtime_owner_state)
        return self unless @_phronomy_runtime_owner.equal?(runtime)

        @_phronomy_runtime_owner_state = :released
        self
      end

      public

      # Internal EventLoop apply hook used only after a successful durable
      # operation result has been validated by ExecutionCoordinator.
      def __replace_root(root)
        @root = root
      end

      private

      attr_reader :_phronomy_event_listener

      def initialize_owned_state(
        agent_id:,
        context:,
        knowledge:,
        persistence:,
        metadata:,
        load_existing:
      )
        @persistence = persistence ||
          Phronomy::Agent::Settings.current.agent_store ||
          DefaultPersistence.build
        @agent_id = agent_id.to_s.freeze

        if load_existing
          root = records = nil
          receipts = IdentityWrite.supported?(@persistence)
          @persistence.transaction do |tx|
            tx.identity_receipts.guard!(@agent_id) if receipts
            begin
              root = tx.agents.load(@agent_id)
            rescue Phronomy::Persistence::NotFoundError => error
              raise if error.is_a?(Phronomy::AgentNotFoundError)
              raise Phronomy::AgentNotFoundError.new(agent_id: @agent_id), cause: error
            end
            records = tx.journals.read(
              @agent_id,
              limit: root.journal_position
            )
            @_phronomy_identity_generation = tx.identity_receipts.read(@agent_id)&.operation_id if receipts
          end
          validate_loaded_definition!(root)
          @root = root
          @_phronomy_journal_records = Array(records).dup.freeze
        else
          update = create_agent_root!(
            context: context,
            knowledge: knowledge,
            metadata: metadata
          )
          @root = update.root
          @_phronomy_journal_records = update.records
          @_phronomy_identity_generation = @_phronomy_identity_write.generation
        end
      ensure
        @_phronomy_identity_write = nil
      end

      def validate_loaded_definition!(loaded)
        definition = self.class.agent_definition
        return if current_definition_compatible?(loaded, definition)

        raise Phronomy::ConfigurationError,
          "Agent definition mismatch for #{@agent_id}: stored " \
          "#{loaded.agent_definition_id}@#{loaded.agent_definition_version}, runtime " \
          "#{definition.fetch(:id)}@#{definition.fetch(:version)}"
      end

      def current_definition_compatible?(loaded, runtime_definition)
        loaded.agent_definition_id == runtime_definition.fetch(:id) &&
          loaded.agent_definition_version == runtime_definition.fetch(:version)
      end

      def create_agent_root!(context:, knowledge:, metadata:)
        definition = self.class.agent_definition
        state_writer.create_root(
          definition: definition, context: context, knowledge: knowledge, metadata: metadata,
          retention: @initial_retention, write: @_phronomy_identity_write
        )
      end

      def mutate_context!(kind, context_affecting: true)
        __assert_live_agent!
        current = agent_root
        update = state_writer.mutate_context(
          root: current, kind: kind, context_affecting: context_affecting
        ) { |root| yield(root) }
        apply_state_update(update)
      end

      def state_writer
        StateWriter.new(persistence: persistence, agent_id: agent_id)
      end

      def apply_state_update(update)
        _append_journal_records(update.records)
        @root = update.root
      end

      def _journal_records_snapshot
        @_phronomy_journal_records || [].freeze
      end

      def _append_journal_records(records)
        incoming = Array(records)
        return _journal_records_snapshot if incoming.empty?

        @_phronomy_journal_records =
          (_journal_records_snapshot + incoming).freeze
      end

      public

      def tool_approval_policy(&block)
        __with_operation do
          __assert_live_agent!
          raise ArgumentError, "tool_approval_policy requires a block" unless block

          _approval_configuration_mutex.synchronize { @tool_approval_policy = block }
          self
        end
      end

      private

      def __assert_agent_accessible!
        case @_phronomy_runtime_owner_state
        when :constructing, :live
          true
        when :purged
          raise Phronomy::AgentPurgedError, "Agent #{agent_id.inspect} has been purged"
        when :unloaded
          raise Phronomy::AgentUnloadedError.new(agent_id: agent_id)
        when :purging
          raise Phronomy::Error, "Agent #{agent_id.inspect} is being purged"
        when :recovery_required
          raise Phronomy::Error,
            "Agent #{agent_id.inspect} ownership requires durable recovery/reconciliation"
        else
          raise Phronomy::RuntimeShutdownError,
            "Agent #{agent_id.inspect} is detached from its Runtime"
        end
      end

      def __assert_live_agent!
        __assert_agent_accessible!
        return true if @_phronomy_runtime_owner_state == :constructing

        runtime = @_phronomy_runtime_owner
        registry = OwnershipRegistry.existing_for(runtime) if runtime
        unless registry&.owned?(self)
          raise Phronomy::RuntimeShutdownError,
            "Agent #{agent_id.inspect} is no longer the live owner in its Runtime"
        end
        true
      end

      protected def _prepare_invocation_config(config, invocation_context)
        __assert_live_agent!
        _reject_removed_generic_identity_keys!(config)
        if config.keys.any? { |key| %w[output_schema schema_delivery response_schema phronomy_output_contract].include?(key.to_s) }
          raise ArgumentError, "Use the output_schema and schema_delivery keywords on a new Agent execution"
        end
        invocation_context ?
          config.merge(invocation_context: invocation_context) : config

        # ExecutionCoordinator connects context and individual controls together
        # at admission, before returning the result. Do not arm a second timer
        # here or replace one cancellation source with another.
      end

      def _reject_removed_generic_identity_keys!(config)
        removed_key = [
          :thread_id, "thread_id",
          :session_id, "session_id",
          :agent_invocation_id, "agent_invocation_id"
        ].find { |key| config.key?(key) }
        return unless removed_key

        raise ArgumentError,
          "Agent identity #{removed_key.inspect} was removed; " \
          "use purpose-specific domain identifiers or application tracing metadata"
      end

      def _check_event_loop_reentrancy(sync_method, async_method)
        if Phronomy::WaitPolicy.blocking_forbidden?
          raise Phronomy::EventLoopReentrancyError,
            "#{self.class.name}##{sync_method} cannot run on the EventLoop thread. " \
            "Use #{async_method} and return immediately."
        end
      end

      def _complete_result_task(task, result)
        task.finish_operation! if task.respond_to?(:finish_operation!)
        task.complete(result)
      end

      def _fail_result_task(task, error)
        task.finish_operation! if task.respond_to?(:finish_operation!)
        task.fail(error)
      end

      def _deliver_stream_event(listener, event)
        return unless listener

        listener.call(event)
        nil
      rescue => callback_error
        callback_error
      end

      def _build_stream_callback_error(event_type:, callback_error:, result:)
        wrapped = Phronomy::StreamCallbackError.new(
          event_type: event_type,
          original_error: callback_error,
          result: result
        )

        begin
          raise wrapped, cause: callback_error
        rescue Phronomy::StreamCallbackError => error
          error.set_backtrace(callback_error.backtrace)
          error
        end
      end

      def _report_stream_callback_error(callback_error, event:, execution_id:,
        callback_error_policy:)
        lines = [
          "[Phronomy] Stream callback failed",
          "event=#{event.type.inspect}",
          "execution_id=#{execution_id || "unknown"}",
          "policy=#{callback_error_policy.inspect}",
          "error=#{callback_error.class}: #{callback_error.message}"
        ]
        Array(callback_error.backtrace).each { |line| lines << "  #{line}" }
        _warn_stream_callback_error(lines.join("\n"))
      rescue => reporting_error
        _kernel_warn_safely(
          "[Phronomy] Failed to report stream callback error: " \
            "#{reporting_error.class}: #{reporting_error.message}"
        )
      end

      def _warn_stream_callback_error(message)
        logger = Phronomy::RuntimeSettings.current.logger
        unless logger
          _kernel_warn_safely(message)
          return
        end

        logger.warn(message)
      rescue => logger_error
        _kernel_warn_safely(
          "#{message}\n" \
            "[Phronomy] Logger failed while reporting a stream callback error: " \
            "#{logger_error.class}: #{logger_error.message}"
        )
      end

      def _kernel_warn_safely(message)
        Kernel.warn(message)
      rescue
        nil
      end

      def _approval_configuration_mutex
        return @approval_configuration_mutex if @approval_configuration_mutex

        APPROVAL_CONFIGURATION_INIT_MUTEX.synchronize do
          @approval_configuration_mutex ||= Mutex.new
        end
      end

      def _approval_configuration_snapshot(invocation_listener = nil)
        _approval_configuration_mutex.synchronize do
          {
            policy: @tool_approval_policy,
            listener: invocation_listener || @tool_approval_listener
          }.freeze
        end
      end

      def _build_caller_meta(config)
        meta = {}
        meta[:user_id] = config[:user_id] if config[:user_id]
        if (ic = config[:invocation_context])
          meta[:task_id] = ic.task_id if ic.task_id
          meta[:parent_task_id] = ic.parent_task_id if ic.parent_task_id
        end
        meta
      end

      def prepare_runtime_input(projection, invocation:)
        tools = projection.tool_classes.map do |tool|
          prepared = prepare_tool_class(tool, invocation: invocation)
          prepared.is_a?(Class) ? prepared.new : prepared
        end
        invocation.tools = tools.to_h { |tool| [tool.name.to_sym, tool] }.freeze
        invocation.messages = projection.messages.dup
        invocation
      end

      def build_llm_request(projection, invocation:)
        definitions = Phronomy::Tool::DefinitionSet.build(tools: invocation.tools.values).definitions
        Phronomy::LLMAdapter::Request.new(
          model_config: projection.model_config, system: projection.system,
          messages: invocation.messages, tools: definitions, message: projection.ask_message,
          response_schema: projection.response_schema
        )
      end

      def build_instructions(input)
        instr = self.class.instructions
        case instr
        when Phronomy::Context::PromptTemplate
          vars = input.is_a?(Hash) ? input : {input: input}
          instr.format_system(**vars) || instr.format(**vars)
        when String then instr
        when Proc then instr.call(input)
        when nil then nil
        end
      end

      def extract_message(input)
        case input
        when String then input
        when Hash then input[:message] || input[:query] || input[:user] || input.to_s
        else input.to_s
        end
      end

      def check_cancellation!(config, message = "invocation cancelled")
        timeout_deadline = config[:phronomy_timeout_deadline]
        raise Phronomy::TimeoutError, message if timeout_deadline&.expired?

        ct = config[:cancellation_token]
        return unless ct&.cancelled?

        if ct.respond_to?(:remaining_monotonic_seconds) &&
            ct.remaining_monotonic_seconds == 0.0
          raise Phronomy::TimeoutError, message
        end
        raise Phronomy::CancellationError, message
      end

      def tool_definition_set(additional_tools: [])
        runtime_tools = (self.class.tools + Array(additional_tools)).freeze
        Phronomy::Tool::DefinitionSet.build(
          tools: runtime_tools.map { |tool| prepare_tool_class(tool) },
          runtime_tools: runtime_tools
        )
      end

      def prepare_tool_class(tool_class, invocation: nil)
        return tool_class unless tool_class.is_a?(Class)

        binding = ToolBinding.new(
          tool_class, alias_name: self.class.tool_aliases[tool_class]
        )
        binding.prepare(result_filters: _tool_result_filters_for(tool_class))
      end
    end
  end
end
