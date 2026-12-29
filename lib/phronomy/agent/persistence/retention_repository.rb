# frozen_string_literal: true

require "digest"

module Phronomy
  module Agent
    module Persistence
      # @api private
      class RetentionRepository
        include Phronomy::Persistence::RecordCodec

        def initialize(view)
          @records = Phronomy::Persistence::VersionedRecords.new(view, StorageSchema::RETENTIONS)
        end

        def retain(retention)
          Phronomy::Persistence::StorageBoundary.call do
            key = Digest::SHA256.hexdigest(Phronomy::CanonicalJSON.dump(retention.to_h))
            encode = -> { build_record("phronomy.agent_retention", "0.1", retention.to_h) }
            @records.ensure_owned(parent: StorageSchema::ROOTS,
              owner: retention.agent_id, fields: {holder: retention.owner_key}, key: key, encode: encode) do |record, fields|
              Phronomy::Persistence::StorageBoundary.invalid!("retention identity mismatch") unless decode(record, fields) == retention
            end
          end
          retention
        end

        def list(agent_id)
          Phronomy::Persistence::StorageBoundary.call do
            @records.owned(agent_id) do |entry|
              decode(entry.record, entry.attributes)
            end
          end
        end

        def release(agent_id:, owner_key:)
          Phronomy::Persistence::StorageBoundary.call do
            @records.remove_owned_if(parent: StorageSchema::ROOTS,
              owner: agent_id) do |record, fields|
              decode(record, fields).owner_key == owner_key
            end
          end
          nil
        end

        private

        def decode(record, fields)
          payload = current_payload!(record, record_type: "phronomy.agent_retention", format_version: "0.1",
            keys: %w[agent_id execution_id owner_key], label: "Agent retention")
          value = Retention.new(**payload.transform_keys(&:to_sym))
          unless fields == {owner: value.agent_id, holder: value.owner_key}
            Phronomy::Persistence::StorageBoundary.invalid!("retention attributes mismatch")
          end
          value
        end
      end
    end
  end
end
