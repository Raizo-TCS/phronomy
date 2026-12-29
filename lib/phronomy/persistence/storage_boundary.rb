# frozen_string_literal: true

module Phronomy
  class Persistence
    # Translate known failures only at the exit from a persistence operation.
    # @api private
    module StorageBoundary
      def self.call
        yield
      rescue Phronomy::Storage::ConflictError => error
        raise_domain_error(ConflictError, error)
      rescue Phronomy::Storage::NotFoundError => error
        raise_domain_error(NotFoundError, error)
      rescue Phronomy::Storage::SerializationError => error
        raise_domain_error(SerializationError, error)
      rescue Phronomy::Storage::TransactionError => error
        raise_domain_error(TransactionError, error)
      rescue Phronomy::Storage::UnsupportedBackendError => error
        raise_domain_error(UnsupportedBackendError, error)
      end

      def self.raise_domain_error(type, original)
        mapped = type.new(original.message)
        mapped.set_backtrace(original.backtrace)
        raise mapped, cause: original
      end
      private_class_method :raise_domain_error

      # Keep the original failure as the cause, including for invalid returned data.
      def self.invalid!(message)
        raise Storage::SerializationError, message
      end

      def self.conflict!(message)
        raise Storage::ConflictError, message
      end

      def self.missing!(message)
        raise Storage::NotFoundError, message
      end
    end
  end
end
