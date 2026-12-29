# frozen_string_literal: true

module Phronomy
  module Agent
    module Persistence
      # Domain-owned metadata; storage never interprets the record payload.
      # @api private
      module StorageSchema
        ROOTS = Phronomy::Persistence::RecordSchema.root(:agent, :roots)
        IDENTITY_RECEIPTS = Phronomy::Agent::IdentityReceipts::DEFINITION
        EXECUTIONS = Phronomy::Persistence::RecordSchema.exclusive(:agent, :executions, parent: ROOTS)
        JOURNAL = Phronomy::Persistence::RecordSchema.history(:agent, :journal, parent: ROOTS)
        CANCELLATIONS = Phronomy::Persistence::RecordSchema.owned(:agent, :cancellations, parent: ROOTS)
        RETENTIONS = Phronomy::Persistence::RecordSchema.owned(:agent, :retentions, parent: ROOTS, fields: [:holder])
      end
    end
  end
end
