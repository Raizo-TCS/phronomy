# frozen_string_literal: true

module Phronomy
  # Marks live framework objects. Each owner opts in and each consumer
  # decides whether it can accept a live object in its own operation.
  # @api private
  module ManagedObject
  end
end
