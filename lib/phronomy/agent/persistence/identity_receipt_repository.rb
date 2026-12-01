# frozen_string_literal: true

module Phronomy
  module Agent
    module Persistence
      # Latest identity mutation per Agent key. It survives removal of the root.
      # @api private
      class IdentityReceiptRepository
        include Phronomy::Storage::RecordCodec

        TYPE = "phronomy.agent_identity_receipt"
        VERSION = "0.1"
        Receipt = Data.define(:revision, :operation_id, :kind)

        def initialize(view)
          @view = view
          @records = view.records(StorageSchema::IDENTITY_RECEIPTS)
        end

        def guard!(key)
          @view.check!(guards: [Phronomy::Storage::GuardRef.new(resource: StorageSchema::IDENTITY_RECEIPTS, key: key)], conditions: [])
        end

        def read(key)
          entry = @records.read(key)
          entry && decode(key, entry)
        end

        def next_receipt(before:, operation_id:, kind:)
          Receipt.new(revision: before ? before.revision + 1 : 0, operation_id: operation_id, kind: kind)
        end

        def write(key, before:, after:)
          payload = {"operation_id" => after.operation_id, "kind" => after.kind.to_s}
          attributes = {key: key, attributes: {}, record: build_record(TYPE, VERSION, payload)}
          entry = if before
            @records.replace(**attributes, expected_revision: before.revision, next_revision: after.revision)
          else
            @records.insert(**attributes, revision: after.revision)
          end
          unless decode(key, entry) == after
            raise Phronomy::Storage::SerializationError, "backend returned a different Agent identity receipt"
          end
          nil
        end

        private

        def decode(key, entry)
          payload = current_payload!(entry.record, record_type: TYPE, format_version: VERSION,
            keys: %w[operation_id kind], label: "Agent identity receipt")
          operation_id, kind = payload.values_at("operation_id", "kind")
          unless entry.key == key && operation_id.is_a?(String) && !operation_id.empty? && %w[create purge].include?(kind)
            raise Phronomy::Storage::SerializationError, "invalid Agent identity receipt"
          end
          Receipt.new(revision: entry.revision, operation_id: operation_id, kind: kind.to_sym)
        end
      end
    end
  end
end
