# frozen_string_literal: true

module Phronomy
  module Agent
    module Persistence
      # Cancellation is monotonic and independent of the in-flight execution
      # revision. Recording intent cannot invalidate a worker's captured base.
      # @api private
      class CancellationRepository
        include Phronomy::Persistence::RecordCodec

        def initialize(view)
          @records = Phronomy::Persistence::VersionedRecords.new(view, StorageSchema::CANCELLATIONS)
        end

        def requested?(agent_id, execution_id)
          Phronomy::Persistence::StorageBoundary.call do
            @records.load(execution_id) do |entry|
              verify!(entry.record, entry.attributes, agent_id, execution_id)
            end || false
          end
        end

        def request(agent_id, execution_id)
          Phronomy::Persistence::StorageBoundary.call do
            encode = -> { build_record("phronomy.agent_cancellation", "0.1", {"agent_id" => agent_id, "execution_id" => execution_id}) }
            @records.ensure_owned(parent: StorageSchema::ROOTS,
              owner: agent_id, key: execution_id, encode: encode) do |record, fields|
              verify!(record, fields, agent_id, execution_id)
            end
          end
          true
        end

        def delete_for_agent(agent_id)
          Phronomy::Persistence::StorageBoundary.call do
            @records.remove_owned(agent_id)
          end
        end

        private

        def verify!(record, fields, agent_id, execution_id)
          payload = current_payload!(record, record_type: "phronomy.agent_cancellation", format_version: "0.1",
            keys: %w[agent_id execution_id], label: "Agent cancellation")
          unless payload == {"agent_id" => agent_id, "execution_id" => execution_id} && fields == {owner: agent_id}
            Phronomy::Persistence::StorageBoundary.invalid!("Cancellation owner mismatch")
          end
          true
        end
      end
    end
  end
end
