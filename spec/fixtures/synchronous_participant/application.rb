# frozen_string_literal: true

require "phronomy"

module ParticipantApplication
  class CaseLookup < Phronomy::Tool::Base
    tool_name "lookup_case_archive"
    description "Read the local archive entry for case-42"

    def execute
      "case-42 archive entry"
    end
  end

  class ReportAgent < Phronomy::Agent::Base
    agent_definition id: "participant-case-report", version: 1
    model "gpt-4o-mini"
    provider :openai
    tools CaseLookup => nil
  end

  # The application retains each completed report until an explicit archive
  # decision. Agent still owns execution records and outcome interpretation.
  class CaseArchiveParticipant
    attr_reader :binding, :execution_id, :commits

    def initialize(store)
      @store = store
      @binding = Phronomy::Agent::ExecutionExtensionState.new(
        binding_key: "case-archive", binding_version: 1
      )
      @owner_key = "case-archive:case-42"
      @commits = Hash.new(0)
    end

    def guard_change(change, scope)
      @store.guard_agents(scope, agent_ids: [change.agent_id])
    end

    def change_evidence(change, scope)
      @store.retained_references(agent_id: change.agent_id, scope: scope)
        .select { |hold| hold.owner_key == @owner_key }.map(&:to_h)
    end

    def commit(change)
      @execution_id = change.execution_id
      @commits[change.kind] += 1
      change.coordinator.atomic do |scope|
        guard_change(change, scope)
        change.prepare_in(scope)
        if change.finishing?
          @store.retain(Phronomy::Agent::Retention.new(
            agent_id: change.agent_id, execution_id: change.execution_id,
            owner_key: @owner_key
          ), scope: scope)
        end
        change.commit_in(scope)
      end
    end

    def release_history(agent_id:, execution_id:)
      @store.coordinator.atomic do |scope|
        @store.guard_agents(scope, agent_ids: [agent_id])
        @store.remove_execution_extension(agent_id: agent_id,
          execution_id: execution_id, binding_key: binding.binding_key, scope: scope)
        @store.release_retention(agent_id: agent_id, owner_key: @owner_key, scope: scope)
      end
    end
  end

  def self.open_session
    stores = Phronomy::PersistenceComposition.in_memory
    agent = ReportAgent.create(persistence: stores.agent)
    participant = CaseArchiveParticipant.new(stores.agent)
    {agent: agent, stores: stores, participant: participant,
     config: {phronomy_execution_participant: participant,
              cancellation_token: Phronomy::Concurrency::CancellationToken.new},
     history_released: false}
  end

  # This policy is called only after a successful execution observation.
  # It is never used to dispose of an uncertain participant save.
  def self.close_completed_session(work)
    raise ArgumentError, "The execution has not completed" unless work[:state] == :completed
    session = work.fetch(:session)
    unless session[:history_released]
      session.fetch(:participant).release_history(
        agent_id: session.fetch(:agent).agent_id,
        execution_id: work.fetch(:execution_result).fetch(:execution_id)
      )
      session[:history_released] = true
    end
    session.fetch(:agent).unload!
    work.merge(state: :closed)
  end
end

module ParticipantApplication
  module Before
    def self.start(session, input)
      task = session.fetch(:agent).invoke_async(input, config: session.fetch(:config))
      {session: session, task: task, state: :observing}
    end
  end
end

module ParticipantApplication
  module After
    def self.start(session, input)
      task = session.fetch(:agent).invoke_async(input, config: session.fetch(:config))
      {session: session, task: task, state: :observing}
    end
  end
end

module ParticipantApplication
  module Before
    def self.observe(work, timeout: nil)
      result = work.fetch(:task).wait_result(timeout: timeout)
      work.merge(state: :completed, execution_result: result, observation_error: nil)
    rescue Phronomy::TimeoutError => error
      raise if work.fetch(:task).done?
      work.merge(state: :observing, observation_error: error)
    rescue => error
      # A failed observation is not permission to unload the original session.
      work.merge(state: :observation_failed, observation_error: error)
    end
  end
end

module ParticipantApplication
  module After
    def self.observe(work, timeout: nil)
      result = work.fetch(:task).wait_result(timeout: timeout)
      work.merge(state: :completed, execution_result: result, observation_error: nil)
    rescue Phronomy::Agent::DispatchRecoveryError => error
      work.merge(state: :held, observation_error: error,
        recovery_kind: :dispatch, recovery: error.recovery)
    rescue Phronomy::Agent::OutcomeRecoveryError => error
      work.merge(state: :held, observation_error: error,
        recovery_kind: :outcome, recovery: error.recovery)
    rescue Phronomy::TimeoutError => error
      raise if work.fetch(:task).done?
      work.merge(state: :observing, observation_error: error)
    rescue => error
      work.merge(state: :observation_failed, observation_error: error)
    end

    # A later explicit inspection uses the original capability. This application
    # never retries the participant callback, Provider work or captured writes.
    def self.begin_reconciliation(work)
      agent = work.fetch(:session).fetch(:agent)
      task = case work.fetch(:recovery_kind)
      when :dispatch then agent.reconcile_dispatch_async(recovery: work.fetch(:recovery))
      when :outcome then agent.reconcile_outcome_async(recovery: work.fetch(:recovery))
      else raise ArgumentError, "Unsupported recovery kind"
      end
      work.merge(recovery_task: task)
    end

    def self.observe_reconciliation(work, timeout: nil)
      receipt = work.fetch(:recovery_task).wait_result(timeout: timeout)
      # This limited synchronous participant has no captured-write replay
      # capability. An unavailable receipt keeps this exact session and owner;
      # it is not successful cleanup or proof that the business result failed.
      work.merge(state: :held, recovery_receipt: receipt, recovery_error: nil)
    rescue Phronomy::TimeoutError => error
      raise if work.fetch(:recovery_task).done?
      work.merge(recovery_error: error)
    rescue => error
      work.merge(state: :held, recovery_error: error)
    end
  end
end

module ParticipantApplication
  def self.run_example(input, version:, session:, timeout: nil)
    application = case version
    when :before then Before
    when :after then After
    else raise ArgumentError, "Unknown application version"
    end
    work = application.observe(application.start(session, input), timeout: timeout)
    (work[:state] == :completed) ? close_completed_session(work) : work
  end
end
