# frozen_string_literal: true

module Phronomy
  module Agent
    # The creation and purge protocol can keep evidence past deletion of an ID.
    # This declaration is shared by store construction and offline catalogs.
    # @api private
    module IdentityReceipts
      DEFINITION = Phronomy::Persistence::RecordSchema.guarded(:agent, :identity_receipts)

      def self.available?(coordinator)
        Phronomy::Persistence::RecordSchema.available?(coordinator, DEFINITION)
      end
    end
  end
end
