# frozen_string_literal: true

module Phronomy
  # Independent notifications share one failure reporter, installed at boot.
  # @api private
  module ExecutionNotifications
    def self.install_reporter(&reporter)
      raise ArgumentError, "A reporter is required" unless reporter

      @reporter = reporter
      nil
    end

    def self.report(kind, error)
      @reporter&.call(kind, error)
    rescue
      # Reporting must not interrupt delivery to the remaining observers.
      nil
    end
  end
end
