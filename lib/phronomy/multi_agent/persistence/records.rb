# frozen_string_literal: true

module Phronomy
  module MultiAgent
    module Persistence
      # Transaction participant for Team's own record operations.
      # @api private
      class Records
        attr_reader :contents, :teams, :team_executions, :handoff_states

        def initialize(view)
          @view = view
          @contents = Phronomy::Persistence::ContentRepository.for(view)
          @teams = TeamRepository.new(view)
          @team_executions = TeamExecutionRepository.new(view)
          @handoff_states = HandoffStateRepository.new(view)
        end

        def guard_team!(team_id)
          Phronomy::Persistence::StorageBoundary.call do
            Phronomy::Persistence::VersionedRecords.lock(@view, StorageSchema::ROOTS, team_id)
          end
        end
      end
    end
  end
end
