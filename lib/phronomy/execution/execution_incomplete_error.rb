# frozen_string_literal: true

require_relative "../common/error"

module Phronomy
  # Progress ended without a confirmed decision. Unfinished positions may
  # have started or even finished their work. Retrying requires reconciliation.
  # @api public
  class ExecutionIncompleteError < Error
    attr_reader :outcomes

    def initialize(message = "Execution could not be completed", outcomes:, code: nil)
      @outcomes = outcomes
      super(message, code: code)
    end
  end
end
