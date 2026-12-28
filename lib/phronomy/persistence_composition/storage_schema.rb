# frozen_string_literal: true

module Phronomy
  module PersistenceComposition
    # One composition catalog, supplied to a neutral storage driver.
    # @api private
    module StorageSchema
      def self.validate!(backend, required: resources)
        Phronomy::Persistence::StorageBoundary.call do
          view = backend.view
          required.each { |resource| view.public_send(resource.kind, resource) }
        end
      end

      def self.resources
        (agent_resources + [Phronomy::MultiAgent::Persistence::StorageSchema::HANDOFF_STATES,
          Phronomy::MultiAgent::Persistence::StorageSchema::ROOTS,
          Phronomy::MultiAgent::Persistence::StorageSchema::EXECUTIONS,
          Phronomy::Workflow::Persistence::StorageSchema::STATES]).freeze
      end

      def self.agent_resources
        [Agent::Persistence::StorageSchema::ROOTS,
          Agent::Persistence::StorageSchema::EXECUTIONS,
          Agent::Persistence::StorageSchema::JOURNAL,
          Agent::Persistence::StorageSchema::RETENTIONS,
          Agent::Persistence::StorageSchema::CANCELLATIONS,
          ContentStore::StorageSchema::CONTENTS].freeze
      end
    end
  end
end
