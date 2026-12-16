# frozen_string_literal: true

module Phronomy
  module Concurrency
    # The cutoff for recording also closes admission to the associated scope.
    # The owner decides when to close and how to publish the snapshot.
    # @api private
    class ResultCollector
      Progress = Data.define(:positions, :remaining)

      attr_reader :size

      def initialize(size)
        @mutex = Mutex.new
        @size = @remaining = size
        @outcomes = Array.new(size)
      end

      def while_open
        @mutex.synchronize { yield if @outcomes }
      end

      def open?
        @mutex.synchronize { !@outcomes.nil? }
      end

      # Report newly recorded positions and the remaining count, or nil for a stale notification.
      # Each position may be claimed exactly once, even for shared sources.
      def record(indices, result)
        status, value, error = result.__snapshot
        return if status == :pending

        while_open do
          recorded = []
          indices.each do |index|
            next if @outcomes.fetch(index)

            @outcomes[index] = Execution::Outcome.new(index: index,
              status: status, value: value, error: error)
            recorded << index
          end
          unless recorded.empty?
            @remaining -= recorded.size
            Progress.new(recorded.freeze, @remaining)
          end
        end
      end

      def close
        snapshot = while_open do
          entries = @outcomes
          @outcomes = nil
          entries
        end
        return unless snapshot

        snapshot.each_index do |index|
          snapshot[index] ||= Execution::Outcome.new(index: index,
            status: :unfinished, value: nil, error: nil)
        end
        snapshot.freeze
      end
    end
  end
end
