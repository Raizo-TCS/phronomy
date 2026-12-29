# frozen_string_literal: true

module Phronomy
  module Agent
    module Persistence
      # Agent revision and journal position form one guarded domain watermark.
      # @api private
      class Watermark
        def initialize(view)
          @history = Phronomy::Persistence::History.new(view, StorageSchema::JOURNAL)
        end

        def check!(agent_id:, agent_revision:, journal_position:)
          Phronomy::Persistence::StorageBoundary.call do
            @history.check!(StorageSchema::ROOTS, agent_id.to_s,
              revision: Integer(agent_revision), position: Integer(journal_position)) do |mismatch|
              label = (mismatch == :revision) ? "agent revision" : "journal position"
              Phronomy::Persistence::StorageBoundary.conflict!("#{label} conflict")
            end
          end
        end
      end
    end
  end
end
