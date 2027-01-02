# frozen_string_literal: true

module Phronomy
  class Persistence
    # Conditional access to one declared collection within an existing view.
    # Callers supply the expected revision and validate the returned version
    # before the operation can commit.
    # @api private
    class VersionedRecords
      Version = Data.define(:key, :revision, :attributes, :record)

      def initialize(view, collection)
        @view = view
        @collection = collection
      end

      # Snapshots supply their initial revision. Updates require a predecessor.
      def self.next_revision(expected, initial: nil)
        return expected + 1 unless expected.nil?
        raise ArgumentError, "a new record needs an initial revision" if initial.nil?
        initial
      end

      def checked_revision(expected, proposed, label:)
        revision = Integer(proposed)
        unless revision == self.class.next_revision(expected)
          StorageBoundary.conflict!("#{label} save must advance revision exactly once")
        end
        revision
      end

      def self.lock(view, collection, key)
        guard = Storage::GuardRef.new(resource: collection, key: key)
        view.check!(guards: [guard], conditions: [])
      end

      def lock(key)
        self.class.lock(@view, @collection, key)
      end

      def load(key, locked: false)
        @view.atomic do |bound|
          self.class.lock(bound, @collection, key) if locked
          entry = bound.records(@collection).read(key)
          entry && yield(version(entry))
        end
      end

      def fetch(key, label:, &decode)
        load(key, &decode) || StorageBoundary.missing!("#{label} not found: #{key}")
      end

      def save(key:, revision:, record:, expected: nil, fields: {}, require_active: false)
        @view.atomic do |bound|
          records = bound.records(@collection)
          entry = if expected.nil?
            records.insert(key: key, revision: revision, attributes: fields, record: record)
          else
            records.replace(key: key, expected_revision: expected, next_revision: revision,
              attributes: fields, record: record, expected_attributes: require_active ? {active: true} : {})
          end
          yield version(entry)
        end
      end

      # A missing snapshot invalidates the previously observed revision.
      def save_snapshot(key:, expected:, revision:, record:, fields: {}, &validate)
        save(key: key, expected: expected, revision: revision, record: record, fields: fields, &validate)
      rescue Storage::NotFoundError => error
        raise Storage::ConflictError, error.message
      end

      def remove(key, expected: nil)
        records = @view.records(@collection)
        return records.delete(key: key) if expected.nil?

        records.delete(key: key, expected_revision: expected)
      end

      def owned(owner, active_only: false, after: nil, limit: nil)
        @view.atomic do |bound|
          index = active_only ? :owner_active : :owner
          fields = active_only ? {owner: owner, active: true} : {owner: owner}
          entries = bound.records(@collection).scan(index: index, equals: fields, after: after, limit: limit)
          entries.map { |entry| yield version(entry) }.freeze
        end
      end

      def remove_owned(owner)
        @view.records(@collection).delete_matching(index: :owner, equals: {owner: owner})
      end

      # Under the same parent lock, validate an existing record or insert once.
      def ensure_owned(parent:, owner:, key:, encode:, fields: {})
        with_owner(parent, owner) do |records|
          if (existing = records.read(key))
            yield existing.record, existing.attributes
          else
            records.insert(key: key, revision: 0, attributes: fields.merge(owner: owner), record: encode.call)
          end
        end
        nil
      end

      def remove_owned_if(parent:, owner:)
        with_owner(parent, owner) do |records|
          records.scan(index: :owner, equals: {owner: owner}).each do |entry|
            if yield(entry.record, entry.attributes)
              records.delete(key: entry.key, expected_revision: entry.revision)
            end
          end
        end
        nil
      end

      def require_idle(parent, owner)
        guard = Storage::GuardRef.new(resource: parent, key: owner)
        idle = Storage::Condition::NoRows.new(resource: @collection, index: :owner_active,
          equals: {owner: owner, active: true})
        @view.check!(guards: [guard], conditions: [idle])
      rescue Storage::ConditionFailedError => error
        raise unless error.condition.equal?(idle)
        yield error.message
      end

      def exclusive(on_busy)
        yield
      rescue Storage::UniqueConstraintError => error
        raise unless error.resource == @collection.id && error.constraint == RecordSchema::ACTIVE_CONSTRAINT
        on_busy.call(error.message)
      end

      private

      def with_owner(parent, owner)
        @view.atomic do |bound|
          self.class.lock(bound, parent, owner)
          yield bound.records(@collection)
        end
      end

      def version(entry)
        Version.new(entry.key, entry.revision, entry.attributes, entry.record)
      end
    end
  end
end
