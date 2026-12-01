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

    # Only a domain owner holding its original terminal capability issues a
    # recipient. Execution does not evaluate application-supplied token methods.
    # @api private
    def initialize(source)
      @source = source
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
      if Phronomy::WaitPolicy.blocking_forbidden?
        raise Phronomy::EventLoopReentrancyError, "stopped custody reconciliation requires an external thread"
      end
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

    # Serializes management of the original operation. Each
    # domain supplies its persistent facts and exact local release predicates.
    # @api private
    module Source
      def reconcile_stopped_terminal(recipient, retry_save: false)
        reservation = Object.new
        begin
          registry = @mutex.synchronize do
            if @stopped_recipient
              return @stopped_receipt if @stopped_recipient.equal?(recipient)
              raise Phronomy::Error, "a different recipient already accepted this terminal disposition"
            end
            if @stopped_read || !@registry || !@uncertain || !@attempts.quiescent_locked?
              raise Phronomy::RuntimeShutdownError, "terminal custody is busy or has no physical completion proof"
            end
            @stopped_read = reservation
            @registry
          end
          unless registry.stopped_workers_quiescent? && registry.owns_terminal_operation?(self)
            raise Phronomy::RuntimeShutdownError, "original dispatcher and workers must have stopped"
          end
          receipt = read_stopped_terminal(retry_save: retry_save)
          Thread.handle_interrupt(Object => :never) do
            registry.transfer_stopped_terminal(self) do
              @mutex.synchronize do
                unless @attempts.quiescent_locked? && @ownership_state == :retained
                  raise Phronomy::RuntimeShutdownError, "original terminal authority changed"
                end
                Phronomy::StoppedTerminalCustody.instance_method(:accept).bind_call(recipient, self, receipt)
                @stopped_recipient, @stopped_receipt = recipient, receipt
              end
            end
            released
          end
          receipt
        ensure
          @mutex.synchronize { @stopped_read = nil if @stopped_read.equal?(reservation) }
        end
      end
    end
  end
end
