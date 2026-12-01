# frozen_string_literal: true

module Phronomy
  module MultiAgent
    # The slot records durable import. Agent owns the independent local
    # completion boundary for that child and its parent.
    # @api private
    class SubagentHistoryRelease
      Proof = Data.define(:extension, :executions, :present_ids, :retentions)
      private_constant :Proof

      def initialize(store, parent_id, execution_id, require_import)
        unless [true, false].include?(require_import)
          raise ArgumentError, "require_import must be true or false"
        end
        @store, @agents = store, store.agent_store
        @parent_id, @execution_id, @require_import = parent_id, execution_id, require_import
        @binding = DurableSubagentCoordinator::BINDING_KEY
        @owner = "subagent:#{execution_id}"
      end

      def call
        if Phronomy::WaitPolicy.blocking_forbidden?
          raise Phronomy::EventLoopReentrancyError, "Subagent history release requires a host thread"
        end
        proof = @store.transaction { |records, scope| capture(records, scope) }
        Phronomy::Agent::ExecutionEnvironment.current.with_idle_history_owners(persistence: @agents, executions: proof.executions) do
          @store.transaction do |records, scope|
            unless capture(records, scope) == proof
              raise Phronomy::Persistence::StateConflictError, "Subagent history authority changed before release"
            end
            @agents.remove_execution_extension(agent_id: @parent_id, execution_id: @execution_id, binding_key: @binding, scope: scope)
            proof.present_ids.each { |id| @agents.release_retention(agent_id: id, owner_key: @owner, scope: scope) }
          end
        end
        true
      end

      private

      def extension(scope)
        @agents.execution_extension(agent_id: @parent_id, execution_id: @execution_id, binding_key: @binding, scope: scope)
      end

      def capture(records, scope)
        unless scope.outermost?
          raise Phronomy::Persistence::TransactionError, "Subagent history release requires an outermost transaction"
        end
        saved = extension(scope)
        raise Phronomy::Persistence::NotFoundError, "Subagent history is absent" unless saved&.state_ref
        snapshot = records.contents.fetch_json(saved.state_ref)
        children = snapshot.fetch("children")
        members = [[@parent_id, @execution_id]] + children.map { |child| child.fetch_values("agent_id", "execution_id") }
        executions = members.group_by(&:first).transform_values { |pairs| pairs.map(&:last).uniq.sort }
        present_ids = executions.keys.sort.select { |id| @agents.exist?(id) }
        @agents.guard_agents(scope, agent_ids: present_ids)
        unless extension(scope) == saved
          raise Phronomy::Persistence::StateConflictError, "Subagent history changed before removal"
        end
        if @require_import && saved.binding_version != 1
          raise Phronomy::ConfigurationError, "Unsupported native subagent history version"
        end
        parent = @agents.observe_execution(agent_id: @parent_id, execution_id: @execution_id, scope: scope)
        raise Phronomy::AgentBusyError, "Subagent history retains unfinished parent" unless parent.terminal?
        children.each { |child| verify_child(child, snapshot, scope) }
        holds = present_ids.to_h do |id|
          retained = @agents.retained_references(agent_id: id, scope: scope)
            .select { |hold| hold.owner_key == @owner }.sort_by { |hold| hold.execution_id.to_s }
          [id, retained]
        end
        Proof.new(extension: saved, executions: executions, present_ids: present_ids, retentions: holds)
      end

      def verify_child(child, snapshot, scope)
        observed = @agents.observe_execution(agent_id: child.fetch("agent_id"), execution_id: child.fetch("execution_id"), scope: scope)
        if @require_import
          correlation = NativeChildAuthority.correlation(@parent_id, @execution_id, child)
          unless observed.terminal? && observed.reservation&.correlation == correlation && child["imported"] == true
            raise Phronomy::AgentBusyError, "Subagent result has not been imported by the parent"
          end
        end
        if !observed.terminal? && !(observed.absent? && snapshot["cancel_requested"])
          raise Phronomy::AgentBusyError, "Subagent history retains unfinished child"
        end
      end
    end
  end
end
