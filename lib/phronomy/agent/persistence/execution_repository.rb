# frozen_string_literal: true

module Phronomy
  module Agent
    module Persistence
      # Owns execution activity, ownership, admission and durable record encoding.
      # @api private
      class ExecutionRepository
        def initialize(view)
          @records = Phronomy::Persistence::VersionedRecords.new(view, StorageSchema::EXECUTIONS)
        end

        def create_active(execution)
          Phronomy::Persistence::StorageBoundary.call do
            Phronomy::Persistence::StorageBoundary.invalid!("create_active requires an active AgentExecution") unless execution.active?
            record = Codec.encode_agent_execution(execution)
            admission do
              @records.save(
                key: execution.execution_id.to_s, revision: Integer(execution.execution_revision),
                fields: attributes(execution), record: record
              ) do |entry|
                decode(entry, execution.execution_id, owner: execution.agent_id,
                  revision: execution.execution_revision, active: true)
              end
            end
          end
        end

        def load(execution_id)
          Phronomy::Persistence::StorageBoundary.call do
            value = @records.load(execution_id.to_s) do |entry|
              decode(entry, execution_id)
            end
            value || Phronomy::Persistence::StorageBoundary.missing!("Execution not found: #{execution_id}")
          end
        end

        def save(execution_id, expected_revision:, execution:)
          Phronomy::Persistence::StorageBoundary.call do
            expected = Integer(expected_revision)
            revision = Integer(execution.execution_revision)
            Phronomy::Persistence::StorageBoundary.conflict!("execution save must advance revision exactly once") unless revision == expected + 1
            unless execution.execution_id.to_s == execution_id.to_s
              Phronomy::Persistence::StorageBoundary.invalid!("Execution identity mismatch")
            end
            record = Codec.encode_agent_execution(execution)
            admission do
              @records.save(
                key: execution_id.to_s, expected: expected, revision: revision,
                fields: attributes(execution), record: record
              ) do |entry|
                decode(entry, execution_id, owner: execution.agent_id, revision: revision, active: execution.active?)
              end
            end
          end
        end

        def list_active(agent_id)
          Phronomy::Persistence::StorageBoundary.call do
            @records.owned(agent_id.to_s, active_only: true) do |entry|
              decode(entry, entry.key, owner: agent_id, active: true)
            end
          end
        end

        def list(agent_id, after: nil, limit: 100)
          Phronomy::Persistence::StorageBoundary.call do
            raise ArgumentError, "limit must be a positive Integer" unless limit.is_a?(Integer) && limit.positive?
            @records.owned(agent_id.to_s, after: after&.to_s, limit: limit) do |entry|
              decode(entry, entry.key, owner: agent_id)
            end
          end
        end

        def delete(execution_id)
          Phronomy::Persistence::StorageBoundary.call do
            @records.remove(execution_id.to_s)
          end
        end

        def delete_for_agent(agent_id)
          Phronomy::Persistence::StorageBoundary.call do
            @records.remove_owned(agent_id.to_s)
          end
        end

        def assert_idle!(agent_id)
          Phronomy::Persistence::StorageBoundary.call do
            @records.require_idle(StorageSchema::ROOTS, agent_id.to_s) do |message|
              raise Phronomy::AgentBusyError, message
            end
          end
        end

        private

        def attributes(execution) = {owner: execution.agent_id.to_s, active: execution.active?}

        def admission(&operation)
          on_busy = ->(message) { raise Phronomy::AgentBusyError, message }
          @records.exclusive(on_busy, &operation)
        end

        def decode(entry, execution_id, owner: nil, revision: nil, active: nil)
          execution = Codec.decode_agent_execution(entry.record)
          valid = entry.key == execution_id.to_s && execution.execution_id == entry.key &&
            execution.execution_revision == entry.revision && attributes(execution) == entry.attributes &&
            (!owner || execution.agent_id == owner.to_s) && (!revision || execution.execution_revision == revision) &&
            (active.nil? || execution.active? == active)
          unless valid
            Phronomy::Persistence::StorageBoundary.invalid!("backend returned another Agent Execution identity/metadata")
          end
          execution
        end
      end
    end
  end
end
