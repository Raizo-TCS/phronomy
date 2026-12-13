# frozen_string_literal: true

module Phronomy
  # The designated in-process recipient of one independently verified terminal
  # disposition. Keep this object across unsuccessful or interrupted calls.
  # @api public
  class StoppedTerminalCustody
    # A detached terminal observation; value is the Agent execution observation
    # or the Workflow snapshot. A confirmed Workflow save failure has no value.
    # @api public
    Receipt = Data.define(:recovery_id, :outcome, :revision, :value, :error)

    # Composition supplies the transfer for each retained operation.
    # @api private
    def self.install_transfer_factory(factory)
      raise ArgumentError, "Stopped terminal transfer factory must be callable" unless factory.respond_to?(:call)
      @transfer_factory = factory
    end

    # @api private
    def self.build_transfer(**options)
      factory = @transfer_factory || raise(Phronomy::ConfigurationError, "Stopped terminal transfer has not been configured")
      factory.call(**options)
    end
    private_class_method :install_transfer_factory, :build_transfer

    # Only a domain owner holding its original terminal capability issues a
    # recipient.
    # @api private
    def initialize(source, check_context:)
      @source = source
      @check_context = check_context
    end
    private_class_method :new

    # Read the original backend and accept the verified disposition. A later
    # call by this same recipient returns its existing receipt, without I/O.
    # @return [Receipt] the disposition accepted by this recipient
    # @api public
    def reconcile
      resolve(retry_save: false)
    end

    # Retry only a complete standalone Agent terminal write on the original
    # Store after its dispatcher and all workers have stopped. An already
    # accepted receipt is returned to this recipient without another write.
    # @return [Receipt]
    # @api public
    def retry_save
      resolve(retry_save: true)
    end

    private

    def resolve(retry_save:)
      @check_context.call
      source = @source
      source ? source.reconcile_stopped_terminal(self, retry_save: retry_save) : @receipt
    end

    def initialize_copy(_original)
      raise TypeError, "a stopped terminal custody recipient cannot be copied"
    end

    # Both source and recipient keep the very same receipt before source release.
    def accept(source, receipt)
      raise ArgumentError, "stopped recipient belongs to another operation" unless @source.equal?(source)
      @receipt, @source = receipt, nil
    end
  end
end
