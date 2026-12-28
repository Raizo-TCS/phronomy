# frozen_string_literal: true

module Phronomy
  # Domain-owned Team metadata, independent of coordination runtime loading.
  # @api private
  module MultiAgent
    module Persistence
      module StorageSchema
        HANDOFF_STATES = Phronomy::Persistence::RecordSchema.snapshot(:handoff, :states, fields: [:active_agent_id])
        ROOTS = Phronomy::Persistence::RecordSchema.root(:team, :roots)
        EXECUTIONS = Phronomy::Persistence::RecordSchema.exclusive(:team, :executions, parent: ROOTS)
      end
    end
  end
end
