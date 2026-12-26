# frozen_string_literal: true

module Phronomy
  # A revocable, process-local completion address. The callback retains only
  # this address; closing it drops its source and receiver, not the source work.
  # @api private
  class WorkflowTaskReception
    Notification = Data.define(:reception, :status, :value, :error)
    DeliveryFailure = Data.define(:reception, :error)
    Cancellation = Data.define(:reception)

    attr_reader :owner_token

    def initialize(receiver:, owner_token:)
      @receiver = receiver
      @owner_token = owner_token
      @mutex = Mutex.new
      @source = nil
      @notified = false
    end

    def watch(source)
      @mutex.synchronize { @source = source if @receiver }
      source.on_complete(&method(:completed))
    end

    def completed(value, error)
      receiver, source = claim
      return unless receiver

      deliver(receiver, Notification.new(reception: self,
        status: source.status, value: value, error: error))
    end

    def cancelled
      receiver, = claim
      deliver(receiver, Cancellation.new(reception: self)) if receiver
    end

    def close
      @mutex.synchronize do
        @receiver = nil
        @source = nil
      end
      nil
    end

    def active?
      @mutex.synchronize { !@receiver.nil? }
    end

    private

    def claim
      @mutex.synchronize do
        return [nil, nil] if @notified || !@receiver

        @notified = true
        [@receiver, @source]
      end
    end

    def deliver(receiver, command)
      return if receiver.post(command)

      receiver.task_delivery_failed(self,
        Phronomy::RuntimeShutdownError.new("Runtime rejected Workflow task completion"))
    rescue => error
      receiver.task_delivery_failed(self, error)
    end
  end
end
