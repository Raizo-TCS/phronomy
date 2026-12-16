# frozen_string_literal: true

module Phronomy
  module Agent
    StreamEvent = Data.define(:type, :payload)

    # Own Agents acquired by the block, then attempt every release. A returned
    # AsyncResult is awaited and unwrapped; a plain value is returned unchanged.
    # @yield [scope] the Runtime-bound owner of newly materialized Agents
    # @yieldparam scope [Phronomy::Agent::Scope]
    # @return [Object] the block value or resolved AsyncResult value
    # @raise [ScopeCleanupError] successful work whose Agent release failed
    # @api public
    def self.open_scope(&block)
      Scope.send(:open, &block)
    end
  end
end

require_relative "../async_event_api"
require_relative "../terminal_recovery_api"
require_relative "../outcome_recovery_api"
require_relative "../approval_recovery_api"
require_relative "../dispatch_recovery_api"
require_relative "../initial_preparation_recovery_api"

unless Phronomy::Agent::Base < Phronomy::Agent::AsyncEventApi
  Phronomy::Agent::Base.prepend(Phronomy::Agent::AsyncEventApi)
end

unless Phronomy::Agent::Base < Phronomy::Agent::TerminalRecoveryApi
  Phronomy::Agent::Base.prepend(Phronomy::Agent::TerminalRecoveryApi)
end

unless Phronomy::Agent::Base < Phronomy::Agent::OutcomeRecoveryApi
  Phronomy::Agent::Base.prepend(Phronomy::Agent::OutcomeRecoveryApi)
end

unless Phronomy::Agent::Base < Phronomy::Agent::ApprovalRecoveryApi
  Phronomy::Agent::Base.prepend(Phronomy::Agent::ApprovalRecoveryApi)
end

unless Phronomy::Agent::Base < Phronomy::Agent::DispatchRecoveryApi
  Phronomy::Agent::Base.prepend(Phronomy::Agent::DispatchRecoveryApi)
end

# Durable Agent Recovery and Agent-incarnation event binding.
require_relative "../recovery/recovery_support"
require_relative "../recovery/recovery_coordinator"

Phronomy::Agent::Base.prepend(Phronomy::Agent::LifetimeApi)

unless Phronomy::Agent::Base < Phronomy::Agent::InitialPreparationRecoveryApi
  Phronomy::Agent::Base.prepend(Phronomy::Agent::InitialPreparationRecoveryApi)
end
