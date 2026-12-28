# frozen_string_literal: true

module Phronomy
  class Persistence
    # Translate logical record requirements into canonical storage declarations.
    # @api private
    module RecordSchema
      ACTIVE_CONSTRAINT = :one_active_owner

      def self.name_for(domain, key) = [domain, key].join(".")
      private_class_method :name_for

      def self.root(domain, key)
        name = name_for(domain, key)
        Storage::Resource.new(id: name, kind: :records, guard: {resource: name, via: :key})
      end

      def self.snapshot(domain, key, fields: [])
        name = name_for(domain, key)
        Storage::Resource.new(id: name, kind: :records, attributes: fields.to_h { |field| [field, :string] })
      end

      def self.history(domain, key, parent:)
        name = name_for(domain, key)
        Storage::Resource.new(id: name, kind: :streams, guard: {resource: parent.id, via: :stream})
      end

      def self.guarded(domain, key)
        name = name_for(domain, key)
        Storage::Resource.new(id: name, kind: :records, guard_missing: true)
      end

      def self.owned(domain, key, parent:, fields: [])
        name = name_for(domain, key)
        columns = [:owner, *fields]
        Storage::Resource.new(id: name, kind: :records, attributes: columns.to_h { |f| [f, :string] },
          immutable_attributes: columns, indexes: columns.to_h { |f| [f, [f]] },
          guard: {resource: parent.id, via: :owner})
      end

      def self.exclusive(domain, key, parent:)
        name = name_for(domain, key)
        Storage::Resource.new(id: name, kind: :records,
          attributes: {owner: :string, active: :boolean}, immutable_attributes: [:owner],
          indexes: {owner: [:owner], owner_active: [:owner, :active]},
          unique: [{name: ACTIVE_CONSTRAINT, fields: [:owner], where: {active: true}}],
          guard: {resource: parent.id, via: :owner})
      end

      def self.available?(coordinator, declaration)
        StorageBoundary.call do
          backend = coordinator.backend
          view = backend.view
          next view.registered_resource?(declaration) if view.respond_to?(:registered_resource?)

          # Existing view wrappers may expose only the documented operations.
          # Absence must be confirmed by the catalog. A mismatched definition
          # or an unavailable catalog must never silently disable a capability.
          unless backend.respond_to?(:resources)
            raise Storage::UnsupportedBackendError, "Cannot verify optional resource registration"
          end
          next false unless backend.resources.key?(declaration.id)

          view.public_send(declaration.kind, declaration)
          true
        end
      end
    end
  end
end
