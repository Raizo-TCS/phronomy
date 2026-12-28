# frozen_string_literal: true

module Phronomy
  module MultiAgent
    module Persistence
      # Owns Team root encoding and validates returned storage metadata.
      # @api private
      class TeamRepository
        def initialize(view)
          @records = Phronomy::Persistence::VersionedRecords.new(view, StorageSchema::ROOTS)
        end

        def create(root)
          Phronomy::Persistence::StorageBoundary.call do
            record = Codec.encode_team_root(root)
            @records.save(key: root.team_id.to_s,
              revision: Integer(root.team_revision), record: record) do |entry|
              decode(entry, root.team_id, revision: root.team_revision)
            end
          end
        end

        def load(team_id)
          Phronomy::Persistence::StorageBoundary.call do
            value = @records.load(team_id.to_s) do |entry|
              decode(entry, team_id)
            end
            value || Phronomy::Persistence::StorageBoundary.missing!("Team not found: #{team_id}")
          end
        end

        def save(team_id, expected_revision:, root:)
          Phronomy::Persistence::StorageBoundary.call do
            expected = Integer(expected_revision)
            revision = Integer(root.team_revision)
            Phronomy::Persistence::StorageBoundary.conflict!("root save must advance revision exactly once") unless revision == expected + 1
            unless root.team_id.to_s == team_id.to_s
              Phronomy::Persistence::StorageBoundary.invalid!("Team root identity mismatch")
            end
            record = Codec.encode_team_root(root)
            @records.save(key: team_id.to_s,
              expected: expected, revision: revision, record: record) do |entry|
              decode(entry, team_id, revision: revision)
            end
          end
        end

        def delete(team_id)
          Phronomy::Persistence::StorageBoundary.call do
            @records.remove(team_id.to_s)
          end
        end

        private

        def decode(entry, team_id, revision: nil)
          root = Codec.decode_team_root(entry.record)
          valid = entry.key == team_id.to_s && root.team_id == entry.key &&
            root.team_revision == entry.revision && (!revision || revision == entry.revision)
          unless valid
            Phronomy::Persistence::StorageBoundary.invalid!("backend returned another Team identity/revision")
          end
          root
        end
      end
    end
  end
end
