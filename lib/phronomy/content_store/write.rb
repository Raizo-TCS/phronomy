# frozen_string_literal: true

module Phronomy
  module ContentStore
    # A detached write retains the original reference, bytes and version only.
    # The caller owns the transaction and decides when to replay or verify it.
    # @api private
    Write = Data.define(:reference, :bytes, :canonicalization_version) do
      def self.persist_all!(writes, to:, mismatch:)
        writes.each do |write|
          saved = to.put(write.bytes, canonicalization_version: write.canonicalization_version)
          raise IntegrityError, mismatch unless saved == write.reference
        end
      end

      def self.verify_all!(writes, from:, mismatch:)
        writes.each do |write|
          raise IntegrityError, mismatch unless from.fetch(write.reference) == write.bytes
        end
      end
    end
  end
end
