# frozen_string_literal: true

require "securerandom"

module Phronomy
  module Agent
    # Evidence from the exact synchronous Store transaction changing an Agent ID.
    # The caller retains the local reservation while this transaction settles.
    # @api private
    class IdentityWrite
      def self.supported?(store)
        store.respond_to?(:identity_receipts?) && store.identity_receipts?
      end

      def initialize(agent_id:, kind:, agent_class:, generation: nil)
        @agent_id, @kind, @agent_class = agent_id, kind, agent_class
        @generation = generation
      end

      def perform(persistence)
        @store = persistence
        receipts = self.class.supported?(persistence)
        persistence.transaction do |records, scope|
          @scope = scope
          prepare_receipt(records) if receipts && scope
          @value = yield records
          record_receipt(records) if @after_receipt
          @prepared = true
          @value
        end
      rescue
        @disposition = observe if !committed? && reconcilable?
        raise unless committed?
        @value
      end

      def prepared? = @prepared

      def committed? = @disposition == :committed || (prepared? && @scope&.outermost? && @scope.committed?)
      def rolled_back? = @disposition == :not_committed
      def reconcilable? = prepared? && @scope&.outermost? && !@after_receipt.nil?
      def generation = @after_receipt&.operation_id

      def matches?(store, expected_class)
        @store.equal?(store) && @agent_class == expected_class
      end

      def retain_observation
        return unless reconcilable?
        @scope = @value = nil
        self
      end

      def observe
        observed = nil
        proof = Phronomy::Persistence::SaveOutcome.compare(before: @before, after: @after) do
          observed = @store.transaction do |records, scope|
            unless scope.outermost?
              raise Phronomy::Persistence::TransactionError, "Agent identity evidence requires a fresh outer Store transaction"
            end
            receipts = records.identity_receipts
            receipts.guard!(@agent_id)
            [receipts.read(@agent_id), read_root(records)]
          end
        end
        return :superseded if proof.disposition == :unknown && observed && superseded?(observed)
        proof.disposition
      end

      private

      def superseded?(observed)
        receipt, root = observed
        receipt && receipt.revision >= @after_receipt.revision &&
          receipt.operation_id != @after_receipt.operation_id && (receipt.kind == :create) == !root.nil?
      end

      def prepare_receipt(records)
        receipts = records.identity_receipts
        receipts.guard!(@agent_id)
        before = receipts.read(@agent_id)
        if @kind == :purge && before&.operation_id != @generation
          raise Phronomy::Persistence::ConflictError, "Agent identity changed before purge"
        end
        @before = [before, ((@kind == :purge) ? read_root(records) : nil)].freeze
        @after_receipt = receipts.next_receipt(before: before, operation_id: SecureRandom.uuid.freeze, kind: @kind)
      end

      def record_receipt(records)
        @after = [@after_receipt, ((@kind == :create) ? @value.root.to_h : nil)].freeze
        records.identity_receipts.write(@agent_id, before: @before.first, after: @after_receipt)
      end

      def read_root(records)
        records.agents.load(@agent_id).to_h
      rescue Phronomy::Persistence::NotFoundError
        nil
      end
    end
  end
end
