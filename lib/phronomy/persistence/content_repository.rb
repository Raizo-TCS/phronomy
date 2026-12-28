# frozen_string_literal: true

module Phronomy
  class Persistence
    # Domain-facing content access uses the Persistence failure vocabulary.
    # ContentStore remains a content service over neutral Storage; this facade
    # translates known Storage failures without selecting a physical backend.
    # @api private
    class ContentRepository < Phronomy::ContentStore::Base
      def self.for(view)
        new(Phronomy::ContentStore::StoredContents.new(view))
      end

      def initialize(store)
        @store = store
      end

      def put(bytes, canonicalization_version:)
        StorageBoundary.call { @store.put(bytes, canonicalization_version: canonicalization_version) }
      end

      def fetch(content_id)
        StorageBoundary.call { @store.fetch(content_id) }
      end

      def exist?(content_id)
        StorageBoundary.call { @store.exist?(content_id) }
      end
    end
  end
end
