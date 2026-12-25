# frozen_string_literal: true

require "securerandom"
require "time"
require "digest"

module Phronomy
  module MultiAgent
    # Durable purpose-specific task allocation. Agent owns every Provider/Tool
    # execution; TeamExecution owns queue, assignments and aggregate facts.
    # Scheduling and aggregation must be pure, replay-safe result calculations.
    # @api public
    class TeamCoordinator
      WorkerState = Data.define(:index, :agent_id, :assignment_count, :status) do
        def available? = status == :available
      end
      private_constant :WorkerState

      # Raised before writing an operation; update still verifies readback.
      OperationRejected = Class.new(Phronomy::ConfigurationError)
      private_constant :OperationRejected

      class << self
        # Boot composition supplies a fresh store without selecting it here.
        # @api private
        def install_persistence_factory(factory)
          raise ArgumentError, "factory must respond to call" unless factory.respond_to?(:call)
          raise Phronomy::ConfigurationError, "Team persistence factory already installed" if @persistence_factory
          @persistence_factory = factory
        end

        # @api private
        def build_default_persistence = @persistence_factory.call

        # @api public
        def team_definition(id: nil, version: nil)
          if id || version
            definition_id = id || name
            unless definition_id && !definition_id.to_s.empty? && version && Integer(version).positive?
              raise ArgumentError, "team_definition requires id and positive version"
            end
            @team_definition = {id: (id || name).to_s.freeze, version: Integer(version)}.freeze
          end
          @team_definition || raise(Phronomy::ConfigurationError, "Team must declare team_definition id: ..., version: ...")
        end

        # @api public
        def coordinator_model(value = nil) = value ? @coordinator_model = value : @coordinator_model
        # @api public
        def coordinator_instructions(value = nil) = value ? @coordinator_instructions = value : @coordinator_instructions
        # @api public
        def coordinator_provider(value = nil) = value ? @coordinator_provider = value : @coordinator_provider

        # @api public
        def pool(size:, agent:, on_error: :raise)
          raise ArgumentError, "pool size must be positive" unless Integer(size).positive?
          raise ArgumentError, "on_error must be :raise or :skip" unless %i[raise skip].include?(on_error)
          raise ArgumentError, "pool agent must be an Agent class" unless agent.is_a?(Class) && agent <= Phronomy::Agent::Base
          @pool_size, @worker_agent, @on_error = Integer(size), agent, on_error
        end

        # @api public
        def schedule(&block) = @scheduler = block
        # @api public
        def aggregate(&block) = @aggregator = block

        # @api public
        def new(team_id: SecureRandom.uuid, persistence: nil, metadata: {}, on_event: nil)
          construct(team_id, persistence, metadata, on_event, create: true)
        end

        # @api public
        def create(**options) = new(**options)

        # Hydrates Team facts only; use resume with the exact run ID to continue.
        # @api public
        def load(team_id, persistence:, on_event: nil)
          owner = get(team_id)
          if owner && on_event
            raise Phronomy::ConfigurationError, "Team #{team_id} is already live; listener cannot be rebound"
          end
          construct(team_id, persistence, {}, on_event, create: false)
        end

        # @api public
        def get(team_id)
          ExecutionEnvironment.existing&.existing_ownership&.get(team_id.to_s, klass: self)
        end

        # @api private
        def _coordinator_model = @coordinator_model
        # @api private
        def _coordinator_instructions = @coordinator_instructions
        # @api private
        def _coordinator_provider = @coordinator_provider
        # @api private
        def _pool_size = @pool_size || 1
        # @api private
        def _worker_agent = @worker_agent
        # @api private
        def _on_error = @on_error || :raise
        # @api private
        def _scheduler = @scheduler
        # @api private
        def _aggregator = @aggregator

        private

        def construct(id, persistence, metadata, listener, create:)
          raise Phronomy::EventLoopReentrancyError, "Team construction cannot block EventLoop" if Phronomy::WaitPolicy.blocking_forbidden?
          key = id.to_s
          raise ArgumentError, "team_id must not be empty" if key.empty?
          store = persistence || Phronomy::MultiAgent::Store.configured || TeamCoordinator.build_default_persistence
          environment = ExecutionEnvironment.current
          environment.ownership.fetch(key, klass: self, create: create, persistence: store) do
            instance = allocate
            instance.send(:initialize, key.freeze, store, metadata, listener, environment, create: create)
            instance
          end
        end
      end

      # @api public
      attr_reader :team_id, :persistence

      # @api public
      def invoke(team_input, config: {})
        with_admission do
          reject_other_pending_cancellation!
          execution = admit(team_input.to_s, config)
          run(execution.team_execution_id, config)
        end
      end

      # Callback events are observations of committed assignments, never an outbox.
      # @api public
      def stream(team_input, config: {}, &block)
        with_admission do
          reject_other_pending_cancellation!
          execution = admit(team_input.to_s, config)
          run(execution.team_execution_id, config, &block)
        end
      end

      # @api public
      def resume(team_execution_id, config: {})
        with_admission { run(team_execution_id.to_s, config) }
      end

      # No live Agent loading or callbacks are needed for result discovery.
      # @api public
      def result(team_execution_id)
        execution = read_execution(team_execution_id)
        persistence.result(execution.team_execution_id)
      end

      # @api public
      def executions(after: nil, limit: 100)
        persistence.runs(team_id, after: after, limit: limit)
      end

      # Requests cancellation of this run only. Existing Agent cancellation and
      # Recovery settle admitted children; reserved absent children are not started.
      # @api public
      def cancel(team_execution_id)
        assert_caller!
        id = team_execution_id.to_s
        apply_cancellation(id)
        result(id)
      end

      private

      def initialize(id, store, metadata, listener, environment, create:)
        @team_id, @persistence, @listener, @environment = id, store, listener, environment
        @admissions = @environment.admissions
        @cancellation_mutex = Mutex.new
        @cancellation_request = nil
        @coordinator_classes = {}
        definition = self.class.team_definition
        if create
          now = Time.now.utc.iso8601(6)
          intended = TeamRoot.new(team_id: id, team_definition_id: definition.fetch(:id),
            team_definition_version: definition.fetch(:version), team_revision: 0,
            lifecycle_status: "idle", created_at: now, updated_at: now, metadata: metadata)
          begin
            store.transaction { |tx| tx.teams.create(intended) }
          rescue => error
            begin
              confirmed = store.teams.load(id)
            rescue
              # A failed readback cannot turn an unknown create outcome into
              # a claim that the Team is absent or safe to create again.
              raise error, cause: error.cause
            end
            raise error unless confirmed.to_h == intended.to_h
          end
        end
        begin
          root = store.teams.load(id)
        rescue Phronomy::Persistence::NotFoundError => error
          raise if create || error.is_a?(TeamNotFoundError)
          raise TeamNotFoundError.new(team_id: id), cause: error
        end
        unless root.team_definition_id == definition.fetch(:id) && root.team_definition_version == definition.fetch(:version)
          raise Phronomy::ConfigurationError, "Team #{id} definition mismatch"
        end
      end

      def assert_caller!
        raise Phronomy::EventLoopReentrancyError, "Team operation cannot block EventLoop" if Phronomy::WaitPolicy.blocking_forbidden?
        unless @environment.current?
          raise Phronomy::RuntimeShutdownError, "Team #{team_id} belongs to a previous Runtime"
        end
      end

      def with_admission
        assert_caller!
        @admissions.admit!(self)
        admitted = true
        yield
      ensure
        @admissions.release!(self) if admitted
      end

      def read_execution(id)
        execution = persistence.team_executions.load(id)
        unless execution.team_id == team_id
          raise Phronomy::Persistence::StateConflictError, "Team execution #{id} belongs to another Team"
        end
        execution
      end

      def definition_snapshot
        worker = self.class._worker_agent
        raise Phronomy::ConfigurationError, "Team pool agent is missing" unless worker
        {"worker" => worker.agent_definition.transform_keys(&:to_s), "pool_size" => self.class._pool_size,
         "on_error" => self.class._on_error.to_s,
         "coordinator" => self.class.team_definition.transform_keys(&:to_s)}
      end

      def admit(input, config = {})
        context = nil
        if config.key?(:durable_context)
          unless config[:durable_context].is_a?(Hash)
            raise ArgumentError, "config[:durable_context] must be a canonical JSON-compatible Hash"
          end
          context = Phronomy::CanonicalJSON.load(Phronomy::CanonicalJSON.dump(config.fetch(:durable_context)))
        end
        definition = definition_snapshot
        id = SecureRandom.uuid
        now = Time.now.utc.iso8601(6)
        intended = nil
        begin
          persistence.transaction do |tx, scope|
            root = tx.teams.load(team_id)
            raise TeamBusyError.new("Team #{team_id} has an active run; use resume", team_id: team_id) unless tx.team_executions.list_active(team_id).empty?
            intended = TeamExecution.new(team_execution_id: id, team_id: team_id,
              execution_revision: 0, status: "active", phase: "coordinator", input_ref: tx.contents.put_text(input),
              coordinator: {"agent_id" => SecureRandom.uuid, "execution_id" => SecureRandom.uuid, "state" => "reserved"},
              workers: Array.new(self.class._pool_size) { |i| {"index" => i, "agent_id" => SecureRandom.uuid} },
              tasks: [], assignments: [], result_ref: nil, error_ref: nil, created_at: now, updated_at: now,
              metadata: {"definition" => definition, "operations" => {}, "cancel_requested" => false,
                         "durable_context_ref" => config.key?(:durable_context) ? tx.contents.put_json(context) : nil})
            tx.team_executions.create_active(intended)
            tx.teams.save(team_id, expected_revision: root.team_revision, root: root.with(lifecycle_status: "active"))
          end
        rescue => error
          raise error unless intended
          begin
            confirmed = read_execution(id)
          rescue Phronomy::Persistence::NotFoundError
            raise error
          end
          raise error unless confirmed.to_h == intended.to_h
        end
        intended
      end

      # The body only derives immutable facts. Failed readback propagates; it is
      # never interpreted as absence. A known CAS loser may rebase the same fact.
      def update(id)
        attempts = 0
        begin
          intended = nil
          persistence.transaction do |tx, scope|
            tx.guard_team!(team_id)
            current = tx.team_executions.load(id)
            raise Phronomy::Persistence::StateConflictError, "Team execution owner mismatch" unless current.team_id == team_id
            intended = yield(current, tx, scope)
            next if intended.equal?(current)
            tx.team_executions.save(id, expected_revision: current.execution_revision, execution: intended)
            if intended.terminal? && current.active?
              root = tx.teams.load(team_id)
              tx.teams.save(team_id, expected_revision: root.team_revision, root: root.with(lifecycle_status: "idle"))
            end
          end
          intended
        rescue => error
          confirmed = read_execution(id)
          return confirmed if intended && confirmed.to_h == intended.to_h
          if error.is_a?(Phronomy::Persistence::ConflictError) && (attempts += 1) < 8
            retry
          end
          raise error
        end
      end

      def run(id, config)
        reject_other_pending_cancellation!(id)
        current = read_execution(id)
        request = cancellation_request(id)
        observations = request.observations
        return terminal_value(current, observations) if current.terminal?
        unless current.metadata.fetch("definition") == definition_snapshot
          raise Phronomy::ConfigurationError, "Team execution #{id} pool/definition mismatch"
        end
        token = request.token
        cancellation_subscriptions = Phronomy::Concurrency::ResultSubscriptions.new
        registration = nil
        begin
          registration = request.attach
          callback = proc { request.request(registration) }
          cancellation_subscriptions.explicit_cancellation(config[:cancellation_token], &callback)
          request.confirm(cancel: true) if current.metadata["cancel_requested"]
          loop do
            deliver_cancellation(request)
            current = read_execution(id)
            return terminal_value(current, observations) if current.terminal?
            token.cancel! if cancellation_requested?(current)
            action, subject = next_run_action(current)
            case action
            when :coordinator
              outcome = run_child(current, current.coordinator, coordinator_class(id),
                persistence.contents.fetch_text(current.input_ref), "coordinator", config, token, observations, request)
              update(id) do |fresh, _tx|
                fresh.with(phase: "workers", coordinator: fresh.coordinator.merge(
                  "state" => outcome[:status].to_s, "result_ref" => outcome[:result_ref], "error_ref" => outcome[:error_ref]
                ))
              end
              next
            when :assignment
              unfinished = subject
              worker = current.workers.fetch(unfinished.fetch("worker"))
              task = current.tasks.find { |item| item.fetch("id") == unfinished.fetch("task_id") }
              outcome = run_child(current, worker.merge("execution_id" => unfinished.fetch("execution_id")),
                self.class._worker_agent, task.fetch("description"), unfinished.fetch("task_id"), config, token, observations, request)
              saved = record_assignment(id, unfinished, outcome)
              entry = assignment_values(saved).find { |item| item.fetch(:task).fetch(:id) == task.fetch("id") }
              yield entry.merge(type: outcome[:error] ? :task_failed : :task_completed) if block_given?
              next
            when :failed
              return terminal_value(finish_error(id, persistence.contents.fetch_json(subject.fetch("error_ref"))), observations)
            when :cancelled
              return terminal_value(finish_error(id, {"class" => "Phronomy::CancellationError", "message" => "Team run cancelled"}, status: "cancelled"), observations)
            when :reserve
              reserve_assignment(current, subject)
              next
            end
            values = assignment_values(current)
            aggregate = self.class._aggregator
            next if deliver_cancellation(request)
            begin
              output = Phronomy::Values::Serializable.convert(aggregate ? aggregate.call(values) : values, unsupported_message: "Team result is not canonically serializable")
              Phronomy::CanonicalJSON.dump(output)
            rescue => error
              return terminal_value(finish_error(id, Phronomy::Error.diagnostic(error)), observations)
            end
            next if deliver_cancellation(request)
            # Aggregate may be replayed only until the canonical outcome commits.
            completed = update(id) do |fresh, tx, scope|
              next fresh if fresh.terminal? || fresh.metadata["cancel_requested"]
              fresh.with(status: "completed", phase: "completed", result_ref: tx.contents.put_json(output))
            end
            next if completed.active?
            return terminal_value(completed, observations)
          end
        rescue Phronomy::Agent::ExecutionRejectedError => error
          terminal_value(finish_rejected_child(id, error), observations)
        rescue Phronomy::CancellationError
          # An absent reserved child is not started just to cancel it. Keep its
          # identity in the terminal Team record for discovery.
          if (failed = failed_child(read_execution(id)))
            terminal_value(finish_error(id, persistence.contents.fetch_json(failed.fetch("error_ref"))), observations)
          else
            terminal_value(finish_error(id, {"class" => "Phronomy::CancellationError", "message" => "Team run cancelled"}, status: "cancelled"), observations)
          end
        ensure
          failure = $!
          cancellation_subscriptions.close
          pending = request.detach(registration) if registration
          if pending && request.pending? && (!failure || failure.is_a?(StandardError)) &&
              !failure.is_a?(TeamCancellationDeliveryError)
            request.failed(failure) if failure
            raise_cancellation_delivery_error(request, failure || request.failure)
          end
        end
      end

      # Interpret only durable child states. Normal execution returns here after
      # each child commit, just as resume does after losing its Runtime observer.
      # Reconcile reservations before claiming completion; a cancelled absent
      # child is handled by run_child without dispatching it.
      def next_run_action(execution)
        return [:coordinator, nil] if execution.phase == "coordinator"
        unfinished = execution.assignments.find { |entry| entry.fetch("state") == "reserved" }
        return [:assignment, unfinished] if unfinished
        failed = failed_child(execution)
        return [:failed, failed] if failed
        return [:cancelled, nil] if cancellation_requested?(execution)

        task = execution.tasks.find { |item| execution.assignments.none? { |entry| entry.fetch("task_id") == item.fetch("id") } }
        task ? [:reserve, task] : [:aggregate, nil]
      end

      def failed_child(execution)
        children = [execution.coordinator]
        children += execution.assignments if execution.metadata.dig("definition", "on_error") == "raise"
        # Filters deliberately block an Agent with a distinct terminal status.
        # Team treats this as a child failure while retaining the blocked fact.
        children.find { |entry| %w[failed blocked].include?(entry.fetch("state")) }
      end

      def cancellation_requested?(execution)
        execution.metadata["cancel_requested"] || execution.coordinator.fetch("state") == "cancelled" ||
          execution.assignments.any? { |entry| entry.fetch("state") == "cancelled" }
      end

      def cancellation_request(id)
        @cancellation_mutex.synchronize do
          unless @cancellation_request&.team_execution_id == id
            @cancellation_request = TeamCancellationRequest.new(team_execution_id: id, admissions: @admissions)
          end
          @cancellation_request
        end
      end

      def matching_cancellation_request(id)
        @cancellation_mutex.synchronize do
          @cancellation_request if @cancellation_request&.team_execution_id == id
        end
      end

      def reject_other_pending_cancellation!(id = nil)
        request = @cancellation_mutex.synchronize { @cancellation_request }
        return unless request&.pending? && request.team_execution_id != id

        raise_cancellation_delivery_error(request, request.failure)
      end

      def raise_cancellation_delivery_error(request, cause)
        raise TeamCancellationDeliveryError.new(team_id: team_id,
          team_execution_id: request.team_execution_id), cause: cause
      end

      def apply_cancellation(id)
        confirmed = update(id) do |current, _tx|
          next current unless current.active?
          current.with(metadata: current.metadata.merge("cancel_requested" => true))
        end
        # Confirm before a public result query: its read failure cannot undo the
        # authoritative cancellation write or retain a discharged local request.
        matching_cancellation_request(id)&.confirm(cancel: true, terminal: confirmed.terminal?)
        confirmed
      end

      def deliver_cancellation(request)
        return unless request.pending?

        apply_cancellation(request.team_execution_id)
      rescue => error
        return unless request.pending?

        request.failed(error)
        raise_cancellation_delivery_error(request, error)
      end

      def run_child(current, slot, klass, input, purpose, config, token, observations, request)
        deliver_cancellation(request)
        id = slot.fetch("agent_id")
        child = klass.get(id)
        unless child
          present = persistence.agent_store.exist?(id)
          token.raise_if_cancelled! unless present
          child = present ? klass.load(id, persistence: persistence.agent_store, on_event: @listener) : klass.create(agent_id: id, persistence: persistence.agent_store, on_event: @listener)
        end
        unless child.persistence.equal?(persistence.agent_store)
          raise Phronomy::ConfigurationError, "Team child #{id} Persistence mismatch"
        end
        child_config = config.merge(cancellation_token: token,
          phronomy_reservation: {"kind" => "team", "team_id" => team_id,
                                 "team_execution_id" => current.team_execution_id, "slot" => purpose})
        child_config = child_config.merge(phronomy_admission: ReservedChildAdmission.new(
          persistence: persistence, owner: child_config.fetch(:phronomy_reservation)
        ))
        if (context_ref = current.metadata["durable_context_ref"])
          child_config = child_config.merge(durable_context: persistence.contents.fetch_json(context_ref))
        end
        operation = child.start_reserved_async(reservation: Phronomy::Agent::ReservedExecution.new(agent_id: id, execution_id: slot.fetch("execution_id"), correlation: child_config.fetch(:phronomy_reservation)), input: input, config: child_config)
        (observations[id] ||= []) << operation
        request.wait(operation) { deliver_cancellation(request) }
      end

      def reserve_assignment(current, task)
        # Team owns this count. Deriving it from retained assignments also
        # makes replay idempotent and avoids consulting the child's journal.
        counts = current.assignments.each_with_object(Hash.new(0)) { |entry, totals| totals[entry.fetch("worker")] += 1 }
        available = current.workers.map { |w| WorkerState.new(index: w.fetch("index"), agent_id: w.fetch("agent_id"), assignment_count: counts[w.fetch("index")], status: :available) }.freeze
        worker = self.class._scheduler ? self.class._scheduler.call(available) : available.min_by(&:assignment_count)
        raise Phronomy::ConfigurationError, "Scheduler must select an available worker slot" unless available.include?(worker)
        reserved = {"task_id" => task.fetch("id"), "worker" => worker.index,
                    "execution_id" => SecureRandom.uuid, "state" => "reserved", "result_ref" => nil, "error_ref" => nil}
        update(current.team_execution_id) do |fresh, _tx|
          next fresh if fresh.metadata["cancel_requested"] || fresh.assignments.any? { |entry| entry.fetch("task_id") == task.fetch("id") }
          fresh.with(assignments: fresh.assignments + [reserved])
        end
      end

      def record_assignment(id, assigned, outcome)
        update(id) do |fresh, _tx|
          entries = fresh.assignments.map do |entry|
            next entry unless entry.fetch("task_id") == assigned.fetch("task_id")
            next entry unless entry.fetch("state") == "reserved"
            raise Phronomy::Persistence::StateConflictError, "Assignment execution changed" unless entry.fetch("execution_id") == outcome.fetch(:execution_id)
            entry.merge("state" => outcome.fetch(:status).to_s,
              "result_ref" => outcome[:result_ref], "error_ref" => outcome[:error_ref])
          end
          fresh.with(assignments: entries)
        end
      end

      def assignment_values(execution)
        execution.assignments.map do |entry|
          task = execution.tasks.find { |item| item.fetch("id") == entry.fetch("task_id") }
          {task: task.transform_keys(&:to_sym), worker: entry.fetch("worker"),
           result: entry["result_ref"] && persistence.contents.fetch_text(entry.fetch("result_ref")),
           error: entry["error_ref"] && persistence.contents.fetch_json(entry.fetch("error_ref"))}.freeze
        end.freeze
      end

      def finish_error(id, error, status: "failed")
        update(id) do |fresh, tx, scope|
          next fresh if fresh.terminal?
          fresh.with(status: status, phase: status, error_ref: tx.contents.put_json(error))
        end
      end

      # The Agent owns rejection classification. Team owns the parent outcome.
      # Its admission guard also fences a competing reserved child start, so an
      # absence observation and the Team terminal write share one decision.
      def finish_rejected_child(id, error)
        update(id) do |fresh, tx, scope|
          next fresh if fresh.terminal?
          slots = [fresh.coordinator] + fresh.assignments.map do |assignment|
            fresh.workers.fetch(assignment.fetch("worker")).merge("execution_id" => assignment.fetch("execution_id"))
          end
          unless slots.any? { |slot| slot.fetch("agent_id") == error.agent_id && slot.fetch("execution_id") == error.execution_id }
            raise Phronomy::Persistence::StateConflictError, "Rejected child does not belong to Team execution #{id}"
          end
          observed = persistence.agent_store.observe_execution(agent_id: error.agent_id,
            execution_id: error.execution_id, scope: scope)
          unless observed.absent?
            raise Phronomy::ExecutionRehydrationRequiredError,
              "Rejected start overlaps an existing child execution #{error.execution_id}; resume the Team"
          end
          fresh.with(status: "failed", phase: "failed", error_ref: tx.contents.put_json(Phronomy::Error.diagnostic(error)))
        end
      end

      def terminal_value(execution, observations)
        matching_cancellation_request(execution.team_execution_id)&.terminal
        raise Phronomy::CancellationError, "Team run #{execution.team_execution_id} cancelled" if execution.status == "cancelled"
        if execution.error_ref
          failure = persistence.contents.fetch_json(execution.error_ref)
          raise Phronomy::Error.from_diagnostic(failure)
        end
        persistence.contents.fetch_json(execution.result_ref)
      ensure
        retire_terminal_children(execution, observations)
        observations.clear if execution.terminal?
      end

      # A confirmed Team terminal result ends ownership of its execution-only
      # children, not their durable histories. Cleanup cannot replace that result.
      def retire_terminal_children(execution, observations)
        return unless execution.terminal?

        id = execution.team_execution_id
        @coordinator_classes.delete(id)
        ([execution.coordinator] + execution.workers).map { |slot| slot.fetch("agent_id") }.uniq.each do |agent_id|
          child = begin
            Phronomy::Agent::Base.get(agent_id)
          rescue Phronomy::AgentBusyError
            # Another terminal observer may already have started its release.
            # get only reports an ownership transition, not an active operation.
            next
          end
          next unless child
          unless child.persistence.equal?(persistence.agent_store)
            raise Phronomy::ConfigurationError, "Team child #{agent_id} Persistence mismatch during release"
          end

          # all_settled observes logical completion. Finalize each observation
          # first so reused workers retain every outstanding physical boundary.
          settled = Array(observations[agent_id]).map do |operation|
            Phronomy::AsyncOperation.finalize(name: "team-child-quiescence",
              cleanup: -> { Phronomy::AsyncResult.completed(nil) },
              on_cleanup_error: ->(_value, _primary, error) { error }) { operation }
          end
          Phronomy::AsyncOperation.finalize(name: "team-child-release",
            cleanup: -> { child.unload_async },
            on_cleanup_error: ->(_value, _primary, error) {
              report_child_release_failure(id, agent_id, error)
              error
            }) { Phronomy::AsyncResult.all_settled(settled) }
        rescue => error
          report_child_release_failure(id, agent_id, error)
        end
      end

      def report_child_release_failure(id, agent_id, error)
        message = "[Phronomy] Team child release failed team_id=#{team_id.inspect} team_execution_id=#{id.inspect} agent_id=#{agent_id.inspect}: #{error.class}: #{error.message}"
        logger = Phronomy::RuntimeSettings.current.logger
        logger ? logger.error(message) : warn(message)
      rescue
        # Reporting failure cannot change a committed Team result or a retained
        # Agent owner. A later terminal resume can retry the existing public API.
        nil
      end

      def coordinator_class(id)
        @coordinator_classes[id] ||= begin
          definition = self.class.team_definition
          model = self.class._coordinator_model
          provider = self.class._coordinator_provider
          instructions = self.class._coordinator_instructions
          enqueue = build_operation_tool(id, :enqueue_task)
          finalize = build_operation_tool(id, :finalize)
          Class.new(Phronomy::Agent::Base) do
            agent_definition id: "team:#{definition.fetch(:id)}:coordinator", version: definition.fetch(:version)
            model(model) if model
            provider(provider) if provider
            instructions(instructions) if instructions
            tools(enqueue => nil, finalize => nil)
            define_method(:__framework_tool_replayable?) { |name| %w[enqueue_task finalize].include?(name) }
          end
        end
      end

      def build_operation_tool(run_id, operation)
        team = self
        Class.new(Phronomy::Tool::Base) do
          def self.__framework_owned_operation? = true
          tool_name operation.to_s
          description((operation == :enqueue_task) ? "Add a task to the worker queue." : "Finish task generation.")
          execution_mode :cooperative
          if operation == :enqueue_task
            param :description, type: :string, desc: "Worker task"
            param :metadata, type: :string, desc: "Optional metadata", required: false
          else
            param :summary, type: :string, desc: "Task generation summary", required: false
          end
          define_method(:call_async) do |args, cancellation_token: nil, config: {}|
            validated, schema_error = validate_arguments(args)
            raise Phronomy::ToolError, schema_error if schema_error
            execute_async(**validated, cancellation_token: cancellation_token, config: config)
          rescue => error
            Phronomy::AsyncResult.deferred(name: "team-operation-failed").tap { |task| task.fail(error) }
          end
          define_method(:execute_async) do |config: {}, cancellation_token: nil, **arguments|
            key = config.fetch(:phronomy_tool_invocation_id)
            Phronomy::Execution.submit(admission: :immediate) do
              team.send(:apply_operation, run_id, key, operation, arguments)
            rescue OperationRejected => error
              raise Phronomy::ConfigurationError.new(error.message, code: error.code)
            rescue Phronomy::CancellationError
              raise
            rescue => error
              raise Phronomy::ExecutionRehydrationRequiredError, "Team operation #{key} needs reconciliation: #{error.message}"
            end
          end
          private :execute_async
        end
      end

      def apply_operation(run_id, key, operation, arguments)
        argument_values = Phronomy::Values::Serializable.convert(arguments, unsupported_message: "Team arguments are not canonically serializable")
        current = update(run_id) do |fresh, tx, scope|
          operations = fresh.metadata.fetch("operations")
          if (prior = operations[key])
            unless prior.fetch("operation") == operation.to_s && prior.fetch("arguments") == argument_values
              raise Phronomy::Persistence::StateConflictError, "Team operation #{key} identity mismatch"
            end
            next fresh
          end
          raise Phronomy::CancellationError, "Team run cancelled" if fresh.metadata["cancel_requested"]
          raise Phronomy::Persistence::StateConflictError, "Team task generation is closed" unless fresh.active? && fresh.phase == "coordinator"
          batch = persistence.agent_store.authorized_operations(scope,
            agent_id: fresh.coordinator.fetch("agent_id"), execution_id: fresh.coordinator.fetch("execution_id"),
            invocation_id: key, name: operation.to_s, arguments: argument_values, names: %w[enqueue_task finalize])
          # All calls passed the Agent authorization barrier. Commit this finite
          # batch in Provider order, so finalize cannot overtake queued tasks.
          tasks = fresh.tasks.dup
          operations = operations.dup
          metadata = fresh.metadata.dup
          batch.each do |entry|
            entry_id = entry.invocation_id
            next if operations.key?(entry_id)
            name = entry.name
            values = entry.arguments
            if name == "enqueue_task"
              if metadata["finalized"]
                raise OperationRejected.new("Cannot enqueue after finalize", code: "team.enqueue_after_finalize")
              end
              task = {"id" => Digest::SHA256.hexdigest(entry_id)[0, 32], "description" => values.fetch("description"), "metadata" => values["metadata"]}
              tasks << task
              output = "Task ##{tasks.length} enqueued: #{task.fetch("description")}"
            else
              output = "Finalized. #{tasks.size} task(s) enqueued. #{values["summary"]}".strip
              metadata["finalized"] = true
            end
            operations[entry_id] = {"operation" => name, "arguments" => values, "result" => output}
          end
          metadata["operations"] = operations
          fresh.with(tasks: tasks, metadata: metadata)
        end
        current.metadata.fetch("operations").fetch(key).fetch("result")
      end
    end
  end
end
