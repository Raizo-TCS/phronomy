# frozen_string_literal: true

module Phronomy
  module ContentStore
    # Prepare content without writing to the backing repository. Readers see
    # staged bytes first. A snapshot preserves every write in original order.
    # @api private
    class StagedContents < Base
      def initialize(contents)
        @contents, @values, @writes = contents, {}, []
      end

      def put(bytes, canonicalization_version:)
        value = String(bytes).b.freeze
        version = Integer(canonicalization_version)
        reference = content_id_for(value).freeze
        @values[reference] = value
        @writes << Write.new(reference: reference, bytes: value, canonicalization_version: version)
        reference
      end

      def writes = @writes.dup.freeze
      def fetch(reference) = @values.fetch(reference) { @contents.fetch(reference) }.dup
      def exist?(reference) = @values.key?(reference) || @contents.exist?(reference)
    end
  end
end
