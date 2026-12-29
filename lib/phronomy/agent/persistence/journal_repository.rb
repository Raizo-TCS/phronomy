# frozen_string_literal: true

module Phronomy
  module Agent
    module Persistence
      # Assigns domain sequence numbers and validates opaque stream entries.
      # @api private
      class JournalRepository
        def initialize(view)
          @history = Phronomy::Persistence::History.new(view, StorageSchema::JOURNAL)
        end

        def append(agent_id, expected_position:, records:)
          Phronomy::Persistence::StorageBoundary.call do
            expected = Integer(expected_position)
            items = Array(records).each_with_index.map do |record, index|
              unless record.agent_id.to_s == agent_id.to_s
                Phronomy::Persistence::StorageBoundary.invalid!("Journal record Agent mismatch")
              end
              sequenced = record.with_sequence(expected + index + 1)
              [sequenced.record_id.to_s, Codec.encode_journal_record(sequenced)]
            end
            @history.append(agent_id.to_s, after: expected, items: items, &decoder(agent_id, expected))
          end
        end

        def read(agent_id, after: nil, limit: nil)
          Phronomy::Persistence::StorageBoundary.call do
            position = after.nil? ? 0 : Integer(after)
            count = limit.nil? ? nil : Integer(limit)
            @history.read(agent_id.to_s, after: position, limit: count, &decoder(agent_id, position))
          end
        end

        def head(agent_id)
          Phronomy::Persistence::StorageBoundary.call { @history.position(agent_id.to_s) }
        end

        def delete(agent_id)
          Phronomy::Persistence::StorageBoundary.call { @history.clear(agent_id.to_s) }
        end

        private

        def decoder(agent_id, after)
          lambda do |document, id, position, index|
            record = Codec.decode_journal_record(document)
            unless record.agent_id == agent_id.to_s && record.record_id == id &&
                record.sequence == position && position == after + index + 1
              Phronomy::Persistence::StorageBoundary.invalid!("backend returned another Journal identity/sequence")
            end
            record
          end
        end
      end
    end
  end
end
