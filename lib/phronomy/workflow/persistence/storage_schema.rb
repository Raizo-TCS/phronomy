# frozen_string_literal: true

module Phronomy
  # Domain-owned Workflow metadata, loadable without the Workflow runtime.
  # @api private
  class Workflow
    module Persistence
      module StorageSchema
        STATES = Phronomy::Persistence::RecordSchema.snapshot(:workflow, :states)
      end
    end
  end
end
