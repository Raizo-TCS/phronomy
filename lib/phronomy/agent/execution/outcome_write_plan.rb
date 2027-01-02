# frozen_string_literal: true

module Phronomy
  module Agent
    # Detached Agent outcome records and content, prepared before backend writes.
    # @api private
    class OutcomeWritePlan
      ContentView = Data.define(:contents)
      attr_reader :outcome, :writes, :journal_records

      def initialize(outcome:, writes:, journal_records: nil)
        @outcome, @writes = outcome, writes.dup.freeze
        @journal_records = journal_records&.dup&.freeze
        freeze
      end

      def after(before:, state_data:, participation:)
        Phronomy::Values::Immutable.copy([
          [outcome.root.to_h, outcome.execution.to_h, outcome.appended_records.map(&:to_h),
            state_data, before.fetch(0).fetch(4)],
          participation
        ])
      end
    end
  end
end
