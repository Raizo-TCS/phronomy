# frozen_string_literal: true

module Phronomy
  module MultiAgent
    # Connects domain registries to the generic Runtime shutdown protocol.
    # Construction does not register participants or start worker resources.
    # @api private
    class EngineEnvironment
      def self.current = new

      def self.existing
        runtime = Phronomy::Runtime.__default_if_initialized
        new(runtime: runtime) if runtime
      end

      def initialize(runtime: Phronomy::Runtime.instance)
        @runtime = runtime
        @submitter = Phronomy::RuntimeExecutionBackend.new(runtime: runtime)
      end

      def admissions
        @runtime.__register_shutdown_participant(
          key: AdmissionRegistry, participant: AdmissionRegistry.new
        )
      end

      def ownership
        existing_ownership || @runtime.__register_shutdown_participant(
          key: TeamOwnershipRegistry, participant: TeamOwnershipRegistry.new
        )
      end

      # Lookup must not register a participant, including during shutdown.
      def existing_ownership = @runtime.__shutdown_participant(key: TeamOwnershipRegistry)

      # Check identity only. A stale owner must not create its successor.
      def current? = @runtime.equal?(Phronomy::Runtime.__default_if_initialized)

      def submit(**options, &operation)
        @submitter.submit(**options, &operation)
      end
    end
  end
end
