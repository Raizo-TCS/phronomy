# frozen_string_literal: true

module Phronomy
  class Persistence
    # Ordered history shares a guard with the versioned state it describes.
    # @api private
    class History
      def initialize(view, history)
        @view = view
        @history = history
      end

      def append(key, after:, items:, &decode)
        entries = items.map { |id, record| Storage::Entry::Append.new(id: id, record: record) }
        @view.atomic do |bound|
          stored = bound.streams(@history).append(stream: key, expected_head: after, entries: entries)
          decode_all(stored, &decode)
        end
      end

      def read(key, after:, limit:, &decode)
        @view.atomic do |bound|
          stored = (limit == 0) ? [] : bound.streams(@history).read(stream: key, after: after, limit: limit)
          decode_all(stored, &decode)
        end
      end

      def position(key) = @view.streams(@history).head(stream: key)
      def clear(key) = @view.streams(@history).delete(stream: key)

      def check!(parent, key, revision:, position:)
        version = Storage::Condition::RevisionIs.new(resource: parent, key: key, expected: revision)
        head = Storage::Condition::StreamHeadIs.new(resource: @history, stream: key, expected: position)
        @view.check!(guards: [Storage::GuardRef.new(resource: parent, key: key)], conditions: [version, head])
      rescue Storage::ConditionFailedError => error
        raise unless version == error.condition || head == error.condition
        yield((version == error.condition) ? :revision : :position)
      end

      private

      def decode_all(entries)
        entries.each_with_index.map { |entry, i| yield(entry.record, entry.id, entry.position, i) }.freeze
      end
    end
  end
end
