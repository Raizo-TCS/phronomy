# frozen_string_literal: true

module Phronomy
  module Values
    # Prepares a Ruby value tree for JSON serialization. Hash keys and Symbol
    # values become Strings; containers are rebuilt and scalar objects retained.
    # This neither freezes values nor validates canonical JSON numbers/encoding.
    # @api private
    module Serializable
      # @api private
      class DuplicateKeyError < ArgumentError; end

      module_function

      # Inspect copied containers without calling custom key or value projections.
      # Only duplicate names already known from ordinary Strings and Symbols
      # constitute a positive observation at this boundary.
      # @api private
      def known_duplicate_keys?(value)
        if value.instance_of?(Hash)
          seen = {}
          value.any? do |key, child|
            if key.instance_of?(String) || key.instance_of?(Symbol)
              name = key.to_s
              return true if seen.key?(name)
              seen[name] = true
            end
            known_duplicate_keys?(child)
          end
        elsif value.instance_of?(Array)
          value.any? { |child| known_duplicate_keys?(child) }
        else
          false
        end
      end

      def convert(value, unsupported_message:, reject_duplicate_keys: false)
        case value
        when Hash
          seen = {} if reject_duplicate_keys
          value.to_h do |key, child|
            name = key.to_s
            if seen
              raise DuplicateKeyError, "duplicate JSON object key after normalization" if seen.key?(name)
              seen[name] = true
            end
            [name, convert(child, unsupported_message: unsupported_message, reject_duplicate_keys: reject_duplicate_keys)]
          end
        when Array
          value.map { |child| convert(child, unsupported_message: unsupported_message, reject_duplicate_keys: reject_duplicate_keys) }
        when String, Integer, Float, TrueClass, FalseClass, NilClass
          value
        when Symbol
          value.to_s
        else
          if value.respond_to?(:to_h)
            convert(value.to_h, unsupported_message: unsupported_message, reject_duplicate_keys: reject_duplicate_keys)
          else
            raise ArgumentError, "#{unsupported_message}: #{value.class}"
          end
        end
      end
    end
  end
end
