# frozen_string_literal: true

module Phronomy
  module MultiAgent
    module Persistence
      # Owns Handoff state encoding and the initial revision.
      # @api private
      class HandoffStateRepository
        def initialize(view)
          @records = Phronomy::Persistence::VersionedRecords.new(view, StorageSchema::HANDOFF_STATES)
        end

        def load(main_agent_id)
          Phronomy::Persistence::StorageBoundary.call do
            @records.load(main_agent_id.to_s) do |entry|
              decode(entry, main_agent_id)
            end
          end
        end

        # Lock before inspecting child existence so cancellation cannot decide
        # that a child is absent using a snapshot from before its admission.
        def load_locked(main_agent_id)
          Phronomy::Persistence::StorageBoundary.call do
            @records.load(main_agent_id.to_s, locked: true) do |entry|
              decode(entry, main_agent_id)
            end
          end
        end

        def save(main_agent_id, expected_revision:, state:)
          Phronomy::Persistence::StorageBoundary.call do
            expected = expected_revision.nil? ? nil : Integer(expected_revision)
            revision = Phronomy::Persistence::VersionedRecords.next_revision(expected, initial: 1)
            unless state.main_agent_id == main_agent_id.to_s && state.handoff_revision == revision
              Phronomy::Persistence::StorageBoundary.invalid!("Handoff identity/revision mismatch")
            end
            record = Codec.encode_handoff_state(state)
            @records.save_snapshot(
              key: main_agent_id.to_s, expected: expected, revision: revision, fields: {active_agent_id: state.active_agent_id}, record: record
            ) do |entry|
              decode(entry, main_agent_id, revision: revision)
            end
          end
        end

        def delete(main_agent_id, expected_revision:)
          Phronomy::Persistence::StorageBoundary.call do
            @records.remove(main_agent_id.to_s, expected: Integer(expected_revision))
          end
        end

        private

        def decode(entry, main_agent_id, revision: nil)
          state = Codec.decode_handoff_state(entry.record)
          valid = entry.key == main_agent_id.to_s && state.main_agent_id == entry.key &&
            state.handoff_revision == entry.revision && (!revision || revision == entry.revision) &&
            entry.attributes == {active_agent_id: state.active_agent_id}
          unless valid
            Phronomy::Persistence::StorageBoundary.invalid!("backend returned another Handoff identity/revision")
          end
          state
        end
      end
    end
  end
end
