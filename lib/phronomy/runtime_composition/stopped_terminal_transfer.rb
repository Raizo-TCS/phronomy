# frozen_string_literal: true

module Phronomy
  # Coordinates one retained operation's transfer to a designated recipient.
  # The operation supplies its own admission predicates and persistent evidence.
  # @api private
  class StoppedTerminalTransfer
    def self.verify_external_thread!
      if Phronomy::WaitPolicy.blocking_forbidden?
        raise Phronomy::EventLoopReentrancyError, "stopped custody reconciliation requires an external thread"
      end
    end

    def initialize(owner:, mutex:, prepare_locked:, verify_locked:, read:)
      @owner, @mutex = owner, mutex
      @prepare_locked, @verify_locked, @read = prepare_locked, verify_locked, read
    end

    def new_recipient
      StoppedTerminalCustody.send(:new, self, check_context: self.class.method(:verify_external_thread!))
    end

    # Read under the originating operation's mutex.
    def receipt_locked = @receipt

    def reconcile_stopped_terminal(recipient, retry_save: false)
      reservation = Object.new
      receiver = @mutex.synchronize do
        return receipt_for!(recipient) if @accepted_recipient

        if @reservation
          raise Phronomy::RuntimeShutdownError, "terminal custody is busy or has no physical completion proof"
        end
        original_receiver = @prepare_locked.call
        @reservation = reservation
        original_receiver
      end
      unless receiver.stopped_workers_quiescent? && receiver.registry.owns_terminal_operation?(@owner)
        raise Phronomy::RuntimeShutdownError, "original dispatcher and workers must have stopped"
      end

      receipt = StoppedTerminalCustody::Receipt.new(**@read.call(retry_save: retry_save))
      accept_and_release(receiver, recipient, receipt)
      receipt
    ensure
      @mutex.synchronize { @reservation = nil if @reservation.equal?(reservation) }
    end

    private

    def receipt_for!(recipient)
      return @receipt if @accepted_recipient.equal?(recipient)

      raise Phronomy::Error, "a different recipient already accepted this terminal disposition"
    end

    def accept_and_release(receiver, recipient, receipt)
      Thread.handle_interrupt(Object => :never) do
        receiver.transfer_stopped_terminal(@owner) do
          @mutex.synchronize do
            @verify_locked.call
            StoppedTerminalCustody.instance_method(:accept).bind_call(recipient, self, receipt)
            @accepted_recipient, @receipt = recipient, receipt
          end
        end
        @owner.released
      end
    end
  end
end
