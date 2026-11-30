# frozen_string_literal: true

module Phronomy
  module Agent
    # Retains the completed record prefix when a native final text conversion
    # raised. Only the original owner can bind independently known text to it.
    # @api private
    class OutcomeTextProjection
      class Required < StandardError
        attr_reader :projection

        def initialize(projection)
          @projection = projection
          super("Native outcome requires its independently known text")
        end
      end

      attr_reader :operation, :state, :records, :calls, :writes

      def initialize(committer:, operation:, state:, records:, calls:, writes:)
        @committer, @state = committer, state
        @operation = operation.with(wiring: nil, runtime_snapshot: nil,
          terminal_view: operation.terminal_view.with(output: nil, response: nil, output_contract: nil))
        @records, @calls, @writes = records.dup.freeze, calls.dup.freeze, writes.dup.freeze
      end

      def bind(before:, state_data:, participation:, persistence:, participant:)
        raise Phronomy::Error, "Outcome text preparation is already bound" if @before
        # Binding the failed field must not consult a failing backend. Only
        # the original retained owner can later materialize this local prefix.
        @store = persistence
        @participant = participant
        @before = Phronomy::Values::Immutable.copy(before)
        @state_data = Phronomy::Values::Immutable.copy(state_data)
        @participation = Phronomy::Values::Immutable.copy(participation)
        self
      end

      def missing? = @text.nil?

      # Called under the owner's existing mutex, outside the recovery worker lane.
      def supply(value)
        raise ArgumentError, "A different text fact is already bound to this outcome" if @text && @text != value
        @text ||= value
        true
      end

      # Called only by the retained owner's serialized recovery worker. Fixed
      # IDs and encoded content remain in the prefix and the completed suffix.
      def materialize(persistence:)
        unless persistence.equal?(@store)
          raise Phronomy::Persistence::StateConflictError, "Outcome text belongs to another Store"
        end
        raise Phronomy::Error, "Native outcome requires its independently known text" unless @text
        unless @preparation
          raise @suffix_error if @suffix_error
          raise Phronomy::Error, "Outcome text preparation did not finish" if @suffix_started
          @suffix_started = true
          begin
            plan = @committer.send(:finish_supplied_output, self, @text)
            after = plan.after(before: @before, state_data: @state_data, participation: @participation)
            @preparation = OutcomePreparation.new({before: @before, after: after, result: plan.outcome}, plan.writes,
              journal_records: plan.journal_records, persistence: persistence, participant: @participant)
          rescue Exception => error # rubocop:disable Lint/RescueException
            @suffix_error = error
            raise
          end
        end
        @preparation.materialize(persistence: persistence)
      end
    end
  end
end
