# frozen_string_literal: true

require "digest"

module Phronomy
  module MultiAgent
    # Owns slot reservations and import progress. The Agent participant stores
    # only this binding's opaque state reference alongside its own transition.
    # @api private
    class DurableSubagentCoordinator
      BINDING_KEY = "phronomy.subagent"
      attr_reader :persistence

      def initialize(agent_class:, persistence:)
        @agent_class, @persistence = agent_class, persistence
        @definitions = agent_class.registered_subagents
      end

      def binding
        Phronomy::Agent::ExecutionExtensionState.new(binding_key: BINDING_KEY, binding_version: 1)
      end

      # Opt in only this binding and its original Agent store. Eligibility runs
      # on the owner thread and must not read persistence or acquire guards.
      private def dispatch_recovery_supported?(execution:, persistence:)
        extension = execution.metadata["execution_extension"]
        persistence.equal?(@persistence.agent_store) &&
          extension&.fetch("binding_key") == BINDING_KEY &&
          extension.fetch("binding_version") == 1
      end

      # Captured values replace live participant wiring after its single commit.
      # Recovery never calls this coordinator's commit or constructs a child.
      private def capture_dispatch_recovery(values:, persistence:)
        unless persistence.equal?(@persistence.agent_store)
          raise Phronomy::Persistence::TransactionError, "Native dispatch proof belongs to another Agent store"
        end
        NativeDispatchEvidence.capture(values: values, persistence: persistence,
          native_persistence: @persistence, binding_key: BINDING_KEY)
      end

      private def outcome_recovery_supported?(execution:, persistence:)
        dispatch_recovery_supported?(execution: execution, persistence: persistence)
      end

      private def capture_outcome_recovery(values:, persistence:)
        NativeOutcomeEvidence.capture(values: values, persistence: persistence,
          native_persistence: @persistence, binding_key: BINDING_KEY)
      end

      private def approval_recovery_supported?(execution:, persistence:)
        dispatch_recovery_supported?(execution: execution, persistence: persistence)
      end

      private def capture_approval_recovery(execution:, persistence:)
        NativeApprovalEvidence.capture(execution: execution, persistence: persistence,
          native_persistence: @persistence, binding_key: BINDING_KEY)
      end

      def guard_change(change, scope)
        snapshot = state_for(change.extension)
        ids = [change.agent_id] + snapshot.fetch("children").filter_map do |child|
          child.fetch("agent_id") if persistence.agent_store.exist?(child.fetch("agent_id"))
        end
        persistence.agent_store.guard_agents(scope, agent_ids: ids)
      end

      # The referenced content is immutable and is part of Agent's commit proof.
      def change_evidence(change, scope)
        NativePersistencePlan.retention_facts(persistence.agent_store.retained_references(agent_id: change.agent_id, scope: scope).map(&:to_h))
      end

      def commit(change)
        persistence.coordinator.atomic do |scope|
          guard_change(change, scope)
          change.prepare_in(scope)
          data, pending = prepare_native_change(change, scope)
          unless data.fetch("children").empty?
            persistence.agent_store.retain(parent_retention(change), scope: scope)
          end
          persistence.participate(scope) do |records|
            ref = records.contents.put_json(data)
            state = Phronomy::Agent::ExecutionExtensionState.new(binding_key: BINDING_KEY, binding_version: 1, state_ref: ref)
            change.commit_in(scope, state: state, pending: pending)
          end
        end
      end

      # Only native outcome recovery opts into this preparation protocol. The
      # full Agent/native intended save is retained before the first write.
      private def commit_prepared_outcome(change)
        planning = change.__send__(:prepared_outcome_planning, read_facts: method(:read_terminal_facts), select_plan: method(:terminal_outcome_plan))
        persistence.coordinator.atomic do |scope|
          input = planning.materialize_in(scope)
          change.__send__(:apply_prepared_outcome_in, scope, input)
        end
      end

      private def read_terminal_facts(change, scope, retentions, recovering:)
        facts = read_change_facts(change, scope)
        children = facts.fetch(0).fetch("children")
        if recovering && !children.empty?
          unless retentions.include?(parent_retention(change).to_h)
            raise Phronomy::Persistence::StateConflictError, "Native parent custody changed before outcome preparation"
          end
          # A resumed first decision may run the application's first conversion.
          # Check current custody before that boundary, under the same guards
          # and with the same observations used for selection.
          authority = NativeChildAuthority.new(agent_id: change.agent_id, execution_id: change.execution_id,
            children: children, prior_slots: children.map { |child| child.fetch("slot") }, persistence: persistence.agent_store)
          observations = facts.fetch(2)
          authority.assert_current!(persistence: persistence.agent_store, scope: scope, outcome: true) do |id, execution_id|
            observations.fetch([id, execution_id])
          end
        end
        facts
      end

      private def terminal_outcome_plan(change, scope, facts, retentions, &select_approval)
        data, pending = prepare_native_change(change, scope, facts, &select_approval)
        bytes = Phronomy::CanonicalJSON.dump(data)
        reference = "sha256:#{Digest::SHA256.hexdigest(bytes)}"
        state = Phronomy::Agent::ExecutionExtensionState.new(binding_key: BINDING_KEY, binding_version: 1, state_ref: reference)
        holds = retentions.dup
        holds |= [parent_retention(change).to_h] unless data.fetch("children").empty?
        [state, pending, data, NativePersistencePlan.retention_facts(holds)]
      end

      private def parent_retention(change)
        Phronomy::Agent::Retention.new(agent_id: change.agent_id,
          execution_id: change.execution_id, owner_key: "subagent:#{change.execution_id}")
      end

      private def read_change_facts(change, scope)
        snapshot = state_for(change.extension)
        cancelled = snapshot["cancel_requested"] || change.cancel_requested ||
          persistence.agent_store.cancellation_requested?(agent_id: change.agent_id, execution_id: change.execution_id, scope: scope)
        observations = {}
        snapshot.fetch("children").each { |child| observe_child(child, observations, scope) }
        [snapshot, cancelled, observations]
      end

      private def observe_child(child, observations, scope)
        identity = child.fetch_values("agent_id", "execution_id")
        observations[identity] ||= persistence.agent_store.observe_execution(
          agent_id: identity.first, execution_id: identity.last, scope: scope
        )
      end

      private def prepare_native_change(change, scope, facts = nil)
        snapshot, cancelled, observations = facts || read_change_facts(change, scope)
        children = snapshot.fetch("children").map(&:dup)
        children.each do |child|
          observed = observe_child(child, observations, scope)
          # This is import progress, not a replicated child execution state.
          child["imported"] = true if observed.terminal? && change.kind == :dispatch && change.operations.empty?
        end
        change.operations.each do |operation|
          entry = @definitions.find { |name, _| @agent_class.__subagent_tool_name(name) == operation.name }
          next unless entry
          next if children.any? { |child| child.fetch("slot") == operation.invocation_id }
          name, settings = entry
          digest = Digest::SHA256.hexdigest(Phronomy::CanonicalJSON.dump(
            ["phronomy-subagent-v1", change.agent_id, change.execution_id, operation.invocation_id]
          ))
          knowledge = settings.fetch(:inherit_knowledge) ? persistence.agent_store.knowledge_snapshot(agent_id: change.agent_id, scope: scope) : []
          children << {"slot" => operation.invocation_id, "name" => name.to_s,
                       "definition" => settings.fetch(:agent_class).agent_definition.transform_keys(&:to_s),
                       "agent_id" => "subagent-#{digest}", "execution_id" => "subagent-execution-#{digest}",
                       "input" => operation.arguments.fetch("input"), "durable_context" => change.durable_context,
                       "knowledge" => knowledge.map { |item| {"content" => item.content, "metadata" => item.metadata} },
                       "on_error" => settings.fetch(:on_error).to_s, "imported" => false}
        end
        unresolved = children.any? do |child|
          observed = observe_child(child, observations, scope)
          observed.active? || (observed.absent? && !cancelled)
        end
        pending = change.kind == :terminal && unresolved && (change.cancel_requested || change.recovery_required)
        # A parent already waiting for its children must not prepare an approval.
        if block_given? && !pending
          change = yield change
          pending = unresolved && change.recovery_required
        end
        if change.finishing? && !pending
          children.each do |child|
            next if child.fetch("imported")

            # A final parent can adopt an exact durable child outcome even
            # when its Tool callback did not reach the ordinary import path.
            # Keep that custody acknowledgement distinct from business import.
            observed = observe_child(child, observations, scope)
            receipt = terminal_acknowledgement(change.agent_id, change.execution_id, child, observed)
            child["terminal_acknowledgement"] = receipt if receipt
          end
        end
        [snapshot.merge("children" => children, "cancel_requested" => !!cancelled), pending]
      end

      def state_for(extension)
        extension&.state_ref ? persistence.contents.fetch_json(extension.state_ref) : {"children" => [], "cancel_requested" => false}
      end

      # Validate both ends of the reservation in one durable snapshot. Only
      # one direct, unfinished child belongs to this hosted handoff.
      def child_approval_wait(parent_id, parent_execution_id, execution_id, approval_id, parent_revision: nil, live_child: nil)
        store = persistence.agent_store
        persistence.coordinator.atomic do |scope|
          extension = store.execution_extension(agent_id: parent_id, execution_id: parent_execution_id,
            binding_key: BINDING_KEY, scope: scope)
          next unless extension&.state_ref && extension.binding_version == 1
          snapshot = state_for(extension)
          children = snapshot.fetch("children")
          next unless !snapshot["cancel_requested"] && children.size == 1
          child = children.first
          next unless !child.fetch("imported") && child.fetch("execution_id") == execution_id
          next unless matching_child_class?(child, live_child)
          tool_name = @agent_class.__subagent_tool_name(child.fetch("name"))
          next unless tool_name
          next unless store.single_dispatch_wait?(agent_id: parent_id, execution_id: parent_execution_id,
            invocation_id: child.fetch("slot"), name: tool_name, expected_revision: parent_revision, scope: scope)
          next unless hosted_retentions?(parent_id, parent_execution_id, scope)

          child_id = child.fetch("agent_id")
          owner = {"kind" => "subagent", "parent_execution_id" => parent_execution_id,
                   "parent_agent_id" => parent_id, "slot" => child.fetch("slot")}
          retention = Phronomy::Agent::Retention.new(agent_id: child_id, execution_id: execution_id,
            owner_key: "subagent:#{parent_execution_id}")
          wait = store.approval_wait_for(agent_id: child_id, execution_id: execution_id,
            correlation: owner, retentions: [retention], scope: scope)
          wait if wait&.approval_request_id == approval_id
        end
      end

      # Local release requires ordinary import or a separately recorded final
      # parent acknowledgement. Neither disposition releases durable history.
      def completed_child_pair?(parent_id, parent_execution_id, child, live_child:, scope:)
        store = persistence.agent_store
        return false unless store.terminal_execution?(agent_id: parent_id, execution_id: parent_execution_id, scope: scope)
        children = stored_children(parent_id, parent_execution_id, scope)
        return false unless children&.size == 1
        slot = children.first
        return false unless slot.fetch("agent_id") == child.agent_id &&
          slot.fetch("execution_id") == child.execution_id && matching_child_class?(slot, live_child)

        return false unless slot.fetch("imported") == true ||
          terminal_acknowledged?(parent_id, parent_execution_id, slot, scope)

        owner = {"kind" => "subagent", "parent_agent_id" => parent_id, "parent_execution_id" => parent_execution_id,
                 "slot" => slot.fetch("slot")}
        return false unless store.terminal_execution?(agent_id: child.agent_id, execution_id: child.execution_id,
          reservation: owner, scope: scope)
        hold = Phronomy::Agent::Retention.new(agent_id: child.agent_id, execution_id: child.execution_id,
          owner_key: "subagent:#{parent_execution_id}")
        return false unless store.retained_references(agent_id: child.agent_id, scope: scope) == [hold]

        hosted_retentions?(parent_id, parent_execution_id, scope) do |prior_id|
          prior = stored_children(parent_id, prior_id, scope)
          prior && !prior.empty? && prior.all? do |entry|
            entry.fetch("imported") == true || terminal_acknowledged?(parent_id, prior_id, entry, scope)
          end
        end
      end

      private def terminal_acknowledged?(parent_id, parent_execution_id, child, scope)
        saved = child["terminal_acknowledgement"]
        return false unless saved

        observed = persistence.agent_store.observe_execution(agent_id: child.fetch("agent_id"),
          execution_id: child.fetch("execution_id"), scope: scope)
        expected = terminal_acknowledgement(parent_id, parent_execution_id, child, observed)
        expected && saved == expected
      end

      private def terminal_acknowledgement(parent_id, parent_execution_id, child, observed)
        NativeChildAuthority.terminal_acknowledgement(parent_id, parent_execution_id, child, observed)
      end

      private def stored_children(parent_id, execution_id, scope)
        extension = persistence.agent_store.execution_extension(agent_id: parent_id, execution_id: execution_id,
          binding_key: BINDING_KEY, scope: scope)
        state_for(extension).fetch("children") if extension&.state_ref && extension.binding_version == 1
      end

      private def matching_child_class?(slot, live_child)
        klass = self.class.registered_child_class(@agent_class, slot)
        klass && (!live_child || (live_child.agent_id == slot.fetch("agent_id") && live_child.is_a?(klass) &&
          live_child.class.agent_definition == klass.agent_definition && live_child.persistence.equal?(persistence.agent_store)))
      end

      # Retaining the history of an earlier completed native dispatch on this
      # same Agent does not give anyone a live interest in the current run.
      private def hosted_retentions?(agent_id, execution_id, scope)
        store = persistence.agent_store
        current = Phronomy::Agent::Retention.new(agent_id: agent_id, execution_id: execution_id, owner_key: "subagent:#{execution_id}")
        retentions = store.retained_references(agent_id: agent_id, scope: scope)
        retentions.include?(current) && (retentions - [current]).all? do |retention|
          retention.execution_id && retention.owner_key == "subagent:#{retention.execution_id}" &&
            store.terminal_execution?(agent_id: agent_id, execution_id: retention.execution_id, scope: scope) &&
            (!block_given? || yield(retention.execution_id))
        end
      end

      def self.registered_child_class(parent_class, child)
        settings = parent_class.registered_subagents.find { |name, _| name.to_s == child.fetch("name") }&.last
        klass = settings&.fetch(:agent_class)
        klass if klass && klass.agent_definition.transform_keys(&:to_s) == child.fetch("definition")
      end

      def self.start(parent:, tool_invocation_id:, parent_execution_id:, config:)
        completion = Phronomy::AsyncResult.deferred(name: "durable-subagent:#{tool_invocation_id}")
        preparation = Phronomy::Execution.submit(admission: :immediate) do
          store = parent.coordination_store
          extension = parent.persistence.execution_extension(agent_id: parent.agent_id, execution_id: parent_execution_id, binding_key: BINDING_KEY)
          raise Phronomy::ExecutionRehydrationRequiredError, "Missing subagent reservation state" unless extension&.state_ref
          snapshot = store.contents.fetch_json(extension.state_ref)
          child = snapshot.fetch("children").find { |entry| entry.fetch("slot") == tool_invocation_id }
          raise Phronomy::ExecutionRehydrationRequiredError, "Missing reserved child slot" unless child
          klass = registered_child_class(parent.class, child)
          raise Phronomy::ConfigurationError, "Registered child definition changed" unless klass
          id = child.fetch("agent_id")
          retention = Phronomy::Agent::Retention.new(agent_id: id, execution_id: child.fetch("execution_id"), owner_key: "subagent:#{parent_execution_id}")
          agent = klass.get(id)
          unless agent
            if parent.persistence.exist?(id)
              agent = klass.load(id, persistence: parent.persistence, on_event: parent.event_listener)
            else
              raise Phronomy::CancellationError, "Parent reservation was cancelled" if snapshot["cancel_requested"]
              knowledge = child.fetch("knowledge").map { |item| Phronomy::Agent::KnowledgeItem.new(content: item.fetch("content"), metadata: item.fetch("metadata")) }
              agent = klass.create(agent_id: id, persistence: parent.persistence, knowledge: knowledge,
                retention: retention, on_event: parent.event_listener)
            end
          end
          raise Phronomy::ConfigurationError, "Child Persistence mismatch" unless agent.persistence.equal?(parent.persistence)
          [child, agent, store]
        end
        preparation.on_complete do |prepared, failure|
          if failure
            completion.fail(failure.is_a?(Phronomy::CancellationError) ? failure : Phronomy::ExecutionRehydrationRequiredError.new("Child reservation requires recovery: #{failure.message}"))
            next
          end
          child, agent, store = prepared
          owner = {"kind" => "subagent", "parent_execution_id" => parent_execution_id,
                   "parent_agent_id" => parent.agent_id, "slot" => tool_invocation_id}
          child_config = {cancellation_token: config[:cancellation_token] || Phronomy::Concurrency::CancellationToken.new,
                          invocation_context: config[:invocation_context],
                          phronomy_admission: ReservedChildAdmission.new(persistence: store, owner: owner)}.compact
          child_config[:durable_context] = child["durable_context"] if child["durable_context"]
          reservation = Phronomy::Agent::ReservedExecution.new(agent_id: agent.agent_id, execution_id: child.fetch("execution_id"), correlation: owner)
          agent.start_reserved_async(reservation: reservation, input: child.fetch("input"), config: child_config).on_complete do |result, error|
            if error
              completion.fail(error.is_a?(Phronomy::CancellationError) ? error : Phronomy::ExecutionRehydrationRequiredError.new("Child #{reservation.execution_id} is unfinished: #{error.message}"))
            elsif result[:error]
              if child.fetch("on_error") == "skip" && result[:status] != :cancelled
                completion.complete(nil)
              else
                observed = Phronomy::Agent::ExecutionObservation.from_result(result)
                begin
                  observed.value!
                rescue => failure
                  completion.fail(failure)
                end
              end
            else
              completion.complete(result[:output])
            end
          end
        rescue => error
          completion.fail(error)
        end
        completion
      rescue => error
        completion ||= Phronomy::AsyncResult.deferred(name: "durable-subagent")
        completion.fail(error)
        completion
      end
    end
  end
end
