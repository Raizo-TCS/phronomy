# frozen_string_literal: true

module Phronomy
  class Workflow
    module Persistence
      # Owns Workflow snapshot encoding and the initial revision.
      # @api private
      class StateRepository
        def initialize(view)
          @records = Phronomy::Persistence::VersionedRecords.new(view, StorageSchema::STATES)
        end

        def load(workflow_instance_id)
          Phronomy::Persistence::StorageBoundary.call do
            @records.load(workflow_instance_id.to_s) do |entry|
              decode(entry, workflow_instance_id)
            end
          end
        end

        def save(workflow_instance_id, expected_revision:, snapshot:)
          Phronomy::Persistence::StorageBoundary.call do
            expected = expected_revision.nil? ? nil : Integer(expected_revision)
            revision = Phronomy::Persistence::VersionedRecords.next_revision(expected, initial: 1)
            record = Codec.encode_workflow_state(workflow_instance_id: workflow_instance_id,
              workflow_revision: revision, snapshot: snapshot)
            @records.save_snapshot(
              key: workflow_instance_id.to_s, expected: expected, revision: revision, record: record
            ) do |entry|
              decoded = decode(entry, workflow_instance_id)
              unless decoded.fetch(:revision) == revision
                Phronomy::Persistence::StorageBoundary.invalid!("backend returned another Workflow revision")
              end
              revision
            end
          end
        end

        def delete(workflow_instance_id, expected_revision:)
          Phronomy::Persistence::StorageBoundary.call do
            @records.remove(workflow_instance_id.to_s, expected: Integer(expected_revision))
          end
        end

        private

        def decode(entry, workflow_instance_id)
          decoded = Codec.decode_workflow_state(entry.record, expected_workflow_instance_id: workflow_instance_id)
          unless entry.key == workflow_instance_id.to_s && decoded.fetch(:revision) == entry.revision
            Phronomy::Persistence::StorageBoundary.invalid!("backend returned another Workflow identity/revision")
          end
          decoded
        end
      end
    end
  end
end
