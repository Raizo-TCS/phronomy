# frozen_string_literal: true

module Phronomy
  module MultiAgent
    module Persistence
      # Owns execution activity, ownership, admission and durable record encoding.
      # @api private
      class TeamExecutionRepository
        def initialize(view)
          @records = Phronomy::Persistence::VersionedRecords.new(view, StorageSchema::EXECUTIONS)
        end

        def create_active(execution)
          Phronomy::Persistence::StorageBoundary.call do
            Phronomy::Persistence::StorageBoundary.invalid!("create_active requires an active TeamExecution") unless execution.active?
            record = Codec.encode_team_execution(execution)
            admission(execution.team_id) do
              @records.save(
                key: execution.team_execution_id.to_s, revision: Integer(execution.execution_revision),
                fields: attributes(execution), record: record
              ) do |entry|
                decode(entry, execution.team_execution_id, owner: execution.team_id,
                  revision: execution.execution_revision, active: true)
              end
            end
          end
        end

        def load(team_execution_id)
          Phronomy::Persistence::StorageBoundary.call do
            value = @records.load(team_execution_id.to_s) do |entry|
              decode(entry, team_execution_id)
            end
            value || Phronomy::Persistence::StorageBoundary.missing!("TeamExecution not found: #{team_execution_id}")
          end
        end

        def save(team_execution_id, expected_revision:, execution:)
          Phronomy::Persistence::StorageBoundary.call do
            expected = Integer(expected_revision)
            revision = Integer(execution.execution_revision)
            Phronomy::Persistence::StorageBoundary.conflict!("execution save must advance revision exactly once") unless revision == expected + 1
            unless execution.team_execution_id.to_s == team_execution_id.to_s
              Phronomy::Persistence::StorageBoundary.invalid!("Execution identity mismatch")
            end
            record = Codec.encode_team_execution(execution)
            admission(execution.team_id) do
              @records.save(
                key: team_execution_id.to_s, expected: expected, revision: revision,
                fields: attributes(execution), require_active: execution.active?, record: record
              ) do |entry|
                decode(entry, team_execution_id, owner: execution.team_id, revision: revision, active: execution.active?)
              end
            end
          end
        end

        def list_active(team_id)
          Phronomy::Persistence::StorageBoundary.call do
            @records.owned(team_id.to_s, active_only: true) do |entry|
              decode(entry, entry.key, owner: team_id, active: true)
            end
          end
        end

        def list(team_id, after: nil, limit: 100)
          Phronomy::Persistence::StorageBoundary.call do
            raise ArgumentError, "limit must be a positive Integer" unless limit.is_a?(Integer) && limit.positive?
            @records.owned(team_id.to_s, after: after&.to_s, limit: limit) do |entry|
              decode(entry, entry.key, owner: team_id)
            end
          end
        end

        def delete(team_execution_id)
          Phronomy::Persistence::StorageBoundary.call do
            @records.remove(team_execution_id.to_s)
          end
        end

        def delete_for_team(team_id)
          Phronomy::Persistence::StorageBoundary.call do
            @records.remove_owned(team_id.to_s)
          end
        end

        def assert_idle!(team_id)
          Phronomy::Persistence::StorageBoundary.call do
            @records.require_idle(StorageSchema::ROOTS, team_id.to_s) do |message|
              raise Phronomy::MultiAgent::TeamBusyError.new(message, team_id: team_id)
            end
          end
        end

        private

        def attributes(execution) = {owner: execution.team_id.to_s, active: execution.active?}

        def admission(team_id, &operation)
          on_busy = ->(message) { raise Phronomy::MultiAgent::TeamBusyError.new(message, team_id: team_id) }
          @records.exclusive(on_busy, &operation)
        end

        def decode(entry, team_execution_id, owner: nil, revision: nil, active: nil)
          execution = Codec.decode_team_execution(entry.record)
          valid = entry.key == team_execution_id.to_s && execution.team_execution_id == entry.key &&
            execution.execution_revision == entry.revision && attributes(execution) == entry.attributes &&
            (!owner || execution.team_id == owner.to_s) && (!revision || execution.execution_revision == revision) &&
            (active.nil? || execution.active? == active)
          unless valid
            Phronomy::Persistence::StorageBoundary.invalid!("backend returned another Team Execution identity/metadata")
          end
          execution
        end
      end
    end
  end
end
