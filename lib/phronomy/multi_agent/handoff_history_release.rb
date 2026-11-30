# frozen_string_literal: true

module Phronomy
  module MultiAgent
    # A stable routing row can be visible before its terminal worker returns.
    # Reserve the routing caller and every retained local Agent before dropping
    # durable history. The final transaction rechecks the complete authority.
    # @api private
    class HandoffHistoryRelease
      def initialize(store, main_agent_id)
        @store, @agent_store, @main_id = store, store.agent_store, main_agent_id
        @owner_key = "handoff:#{@main_id}"
      end

      def call
        if Phronomy::WaitPolicy.blocking_forbidden?
          raise Phronomy::EventLoopReentrancyError, "Handoff history release requires a host thread"
        end
        route, references = @store.transaction { |records, scope| capture(records, scope) }
        main = Phronomy::Agent::Base.get(@main_id)
        unless main && main.persistence.equal?(@agent_store)
          raise Phronomy::ExecutionRehydrationRequiredError, "Load the Handoff main Agent in its owning Store before removing history"
        end

        admissions = ExecutionEnvironment.current.admissions
        Thread.handle_interrupt(Object => :never) do
          begin
            admissions.admit!(main)
          rescue Phronomy::HandoffError => error
            raise Phronomy::AgentBusyError, error.message
          end
          begin
            Thread.handle_interrupt(Object => :immediate) do
              executions = references.transform_values { |holds| holds.filter_map(&:execution_id) }
              main.__execution_environment.with_idle_history_owners(persistence: @agent_store, executions: executions, anchor: main) do
                remove(route, references)
              end
            end
          ensure
            admissions.release!(main)
          end
        end
      end

      private

      def capture(records, scope)
        unless scope.outermost?
          raise Phronomy::Persistence::TransactionError, "Handoff history release requires an outermost transaction"
        end
        routing = records.handoff_states.load_locked(@main_id)
        raise Phronomy::Persistence::NotFoundError, "Handoff history is absent" unless routing
        ids = (Array(routing.metadata["retained_agent_ids"]) + [@main_id, routing.active_agent_id]).uniq.sort
        @agent_store.guard_agents(scope, agent_ids: ids)
        unless routing.phase == "stable" && ids.all? { |id| @agent_store.active_executions(agent_id: id, scope: scope).empty? }
          raise Phronomy::AgentBusyError, "Handoff history retains unfinished work"
        end
        references = ids.to_h do |id|
          holds = @agent_store.retained_references(agent_id: id, scope: scope)
            .select { |hold| hold.owner_key == @owner_key }.sort_by { |hold| hold.execution_id.to_s }
          raise Phronomy::Persistence::StateConflictError, "Handoff retention is missing" if holds.empty?
          [id, holds]
        end
        [routing.to_h, references]
      end

      def remove(route, references)
        @store.transaction do |records, scope|
          current, holds = capture(records, scope)
          unless current == route && holds == references
            raise Phronomy::Persistence::StateConflictError, "Handoff history authority changed before release"
          end
          records.handoff_states.delete(@main_id, expected_revision: route.fetch("handoff_revision"))
          holds.each_key { |id| @agent_store.release_retention(agent_id: id, owner_key: @owner_key, scope: scope) }
        end
        true
      end
    end
  end
end
