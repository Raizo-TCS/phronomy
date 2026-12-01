# frozen_string_literal: true

module Phronomy
  module Agent
    # Evidence from the exact synchronous Store transaction changing an Agent ID.
    # The caller retains the local reservation while this transaction settles.
    # @api private
    class IdentityWrite
      def perform(persistence)
        persistence.transaction do |records, scope|
          @scope = scope
          @value = yield records
          @prepared = true
          @value
        end
      rescue
        raise unless committed?
        @value
      end

      def prepared? = @prepared

      def committed? = prepared? && @scope&.outermost? && @scope.committed?
    end
  end
end
