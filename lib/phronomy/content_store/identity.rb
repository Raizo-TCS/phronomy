# frozen_string_literal: true

require "digest"

module Phronomy
  module ContentStore
    # A content reference identifies the exact bytes independently of their
    # encoding, canonicalization version and storage location.
    # @api private
    module Identity
      def self.for(bytes) = from_digest(Digest::SHA256.hexdigest(bytes))
      def self.from_digest(digest) = "sha256:#{digest}"
      def self.matches?(reference, bytes) = reference == self.for(bytes)
    end
  end
end
