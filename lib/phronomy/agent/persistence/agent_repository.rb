# frozen_string_literal: true

module Phronomy
  module Agent
    module Persistence
      # Owns Agent root encoding and validates returned storage metadata.
      # @api private
      class AgentRepository
        def initialize(view)
          @records = Phronomy::Persistence::VersionedRecords.new(view, StorageSchema::ROOTS)
        end

        def create(root)
          Phronomy::Persistence::StorageBoundary.call do
            record = Codec.encode_agent_root(root)
            @records.save(key: root.agent_id.to_s,
              revision: Integer(root.agent_revision), record: record) do |entry|
              decode(entry, root.agent_id, revision: root.agent_revision)
            end
          end
        end

        def load(agent_id)
          Phronomy::Persistence::StorageBoundary.call do
            @records.fetch(agent_id.to_s, label: "Agent") { |entry| decode(entry, agent_id) }
          end
        end

        def save(agent_id, expected_revision:, root:)
          Phronomy::Persistence::StorageBoundary.call do
            expected = Integer(expected_revision)
            revision = @records.checked_revision(expected, root.agent_revision, label: "root")
            unless root.agent_id.to_s == agent_id.to_s
              Phronomy::Persistence::StorageBoundary.invalid!("Agent root identity mismatch")
            end
            record = Codec.encode_agent_root(root)
            @records.save(key: agent_id.to_s,
              expected: expected, revision: revision, record: record) do |entry|
              decode(entry, agent_id, revision: revision)
            end
          end
        end

        def delete(agent_id)
          Phronomy::Persistence::StorageBoundary.call do
            @records.remove(agent_id.to_s)
          end
        end

        private

        def decode(entry, agent_id, revision: nil)
          root = Codec.decode_agent_root(entry.record)
          valid = entry.key == agent_id.to_s && root.agent_id == entry.key &&
            root.agent_revision == entry.revision && (!revision || revision == entry.revision)
          unless valid
            Phronomy::Persistence::StorageBoundary.invalid!("backend returned another Agent identity/revision")
          end
          root
        end
      end
    end
  end
end
