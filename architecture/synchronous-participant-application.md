# Synchronous participant application

An application participant joins its own records to Agent's synchronous change.
Agent retains execution, observation and unresolved persistence responsibility;
the application retains its history policy. The public synchronous participant
contract does not authorize callback replay after an ambiguous save.

For example, a report Agent reads the local case-42 archive through a Tool and
returns `case-42 report ready`. Its participant retains the report execution
until an explicit application decision releases that history. A lost save reply
can close the caller's observation while Agent still retains the same work.

## Shared application and explicit cleanup

Both versions use the same Agent, participant, input and cleanup policy. The
participant supplies guarded evidence, enters the original transaction and calls
the one-shot change while that synchronous call remains active. Agent owns its
execution records and result interpretation. Only a confirmed successful report
allows this example to release archive history and unload its Agent.

For the case-42 report, one Tool call lies between two Provider calls. The archive
hold is removed only after the report was observed successfully. If unload is
refused after history removal, the session flag allows a later unload attempt
without repeating the history decision.

```ruby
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
```

## Complete Before and After invocation

Invocation uses the existing public API on both sides. Each returns the exact
Task and session so a failed observation cannot discard the accepted work.
The two functions intentionally have the same behavior and source structure.

For case-42, either version starts the same report and then passes its retained
work object to the corresponding observation function below.

<table>
<thead><tr><th>Before</th><th>After</th></tr></thead>
<tbody><tr><td><pre><code>module ParticipantApplication
  module Before
    def self.start(session, input)
      task = session.fetch(:agent).invoke_async(input, config: session.fetch(:config))
      {session: session, task: task, state: :observing}
    end
  end
end
</code></pre></td><td><pre><code>module ParticipantApplication
  module After
    def self.start(session, input)
      task = session.fetch(:agent).invoke_async(input, config: session.fetch(:config))
      {session: session, task: task, state: :observing}
    end
  end
end
</code></pre></td></tr></tbody>
</table>

## Complete Before and After observation

The normal result and a host-side wait timeout keep their existing meanings.
The changed failure path reports a typed recovery diagnostic and retains the
original recovery capability. An explicit later observation uses that capability;
it does not re-run the participant, Provider or Tool. In the injected save-failure
cases, the original worker returned an unconfirmed save and no complete retained
proof is available. Fresh reconciliation therefore returns `unavailable` and
keeps the exact session and responsibility. A positive late terminal-worker
result can confirm the saved outcome when the original custody and physical
completion conditions hold; a private replay proof is not required for that
confirmation. Fresh dispatch still requires current participant authority.

For example, the archive transaction may have committed but its response and
immediate guarded readback are lost. The Before application can only retain its
failed or unfinished observation. The After application can distinguish the
retained save responsibility and report the reason a later reconciliation cannot
resolve it. It cannot declare successful cleanup or an absent business effect.

The shown After helper records the reconciliation receipt and deliberately keeps
the application session held. It does not automatically turn a confirmed late
terminal receipt into successful application cleanup. Deciding when to consume
that result and release archive history remains application policy. The separate
late-worker integration case exercises that additional confirmation path through
the public recovery API; the example keeps its unresolved-save decision simple.

<table>
<thead><tr><th>Before</th><th>After</th></tr></thead>
<tbody><tr><td><pre><code>module ParticipantApplication
  module Before
    def self.observe(work, timeout: nil)
      result = work.fetch(:task).wait_result(timeout: timeout)
      work.merge(state: :completed, execution_result: result, observation_error: nil)
    rescue Phronomy::TimeoutError =&gt; error
      raise if work.fetch(:task).done?
      work.merge(state: :observing, observation_error: error)
    rescue =&gt; error
      # A failed observation is not permission to unload the original session.
      work.merge(state: :observation_failed, observation_error: error)
    end
  end
end
</code></pre></td><td><pre><code>module ParticipantApplication
  module After
    def self.observe(work, timeout: nil)
      result = work.fetch(:task).wait_result(timeout: timeout)
      work.merge(state: :completed, execution_result: result, observation_error: nil)
    rescue Phronomy::Agent::DispatchRecoveryError =&gt; error
      work.merge(state: :held, observation_error: error,
        recovery_kind: :dispatch, recovery: error.recovery)
    rescue Phronomy::Agent::OutcomeRecoveryError =&gt; error
      work.merge(state: :held, observation_error: error,
        recovery_kind: :outcome, recovery: error.recovery)
    rescue Phronomy::TimeoutError =&gt; error
      raise if work.fetch(:task).done?
      work.merge(state: :observing, observation_error: error)
    rescue =&gt; error
      work.merge(state: :observation_failed, observation_error: error)
    end

    # A later explicit inspection uses the original capability. This application
    # never retries the participant callback, Provider work or captured writes.
    def self.begin_reconciliation(work)
      agent = work.fetch(:session).fetch(:agent)
      task = case work.fetch(:recovery_kind)
      when :dispatch then agent.reconcile_dispatch_async(recovery: work.fetch(:recovery))
      when :outcome then agent.reconcile_outcome_async(recovery: work.fetch(:recovery))
      else raise ArgumentError, &quot;Unsupported recovery kind&quot;
      end
      work.merge(recovery_task: task)
    end

    def self.observe_reconciliation(work, timeout: nil)
      receipt = work.fetch(:recovery_task).wait_result(timeout: timeout)
      # This limited synchronous participant has no captured-write replay
      # capability. An unavailable receipt keeps this exact session and owner;
      # it is not successful cleanup or proof that the business result failed.
      work.merge(state: :held, recovery_receipt: receipt, recovery_error: nil)
    rescue Phronomy::TimeoutError =&gt; error
      raise if work.fetch(:recovery_task).done?
      work.merge(recovery_error: error)
    rescue =&gt; error
      work.merge(state: :held, recovery_error: error)
    end
  end
end
</code></pre></td></tr></tbody>
</table>

The uncertain-save path is an intentional behavior change. Normal input, output,
ordering, explicit history cleanup and unload remain equivalent. An observation
failure is not a business failure or permission to release the job. A host wait
timeout leaves the Task pending; cancelling a Task observation does not itself
prove worker cancellation or physical completion.

## Shared driver and deterministic fixture

The driver chooses one complete application version and performs cleanup only
when that version has observed successful completion. The offline Provider
fixture supplies two fixed replies and refuses unexpected Provider replay. Its
lost-reply participant wraps the real transaction rather than fabricating an
Agent result or a recovery receipt.

Running the driver for case-42 produces the same report with either version.
Selecting `stage: :dispatch` or `stage: :terminal` in the fixture loses one
successful participant reply and its immediate readback, allowing the caller's
held state to be inspected without an HTTP service.

```ruby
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
```

```ruby
# frozen_string_literal: true

require_relative "application"

module ParticipantApplication
  module OfflineFixture
    class Adapter < Phronomy::LLMAdapter::Base
      attr_reader :requests

      def initialize
        @requests = []
      end

      protected

      def perform_complete(request, cancellation_token:)
        cancellation_token&.raise_if_cancelled!
        @requests << request
        case @requests.size
        when 1
          Phronomy::LLMAdapter::Response.new(finish_reason: :tool_calls, tool_calls: [
            Phronomy::Tool::CallRequest.new(id: "lookup-case-42",
              name: "lookup_case_archive", arguments: {})
          ])
        when 2
          Phronomy::LLMAdapter::Response.new(content: "case-42 report ready", finish_reason: :stop)
        else
          raise "Unexpected Provider replay"
        end
      end
    end

    # Fault injection belongs to the verification fixture, not business policy.
    # One successful participant transaction loses its reply and its immediate
    # guarded readback. Subsequent reads become available again.
    class LostReplyParticipant
      def initialize(participant, stage:)
        @participant, @stage = participant, stage
        @faulted = @unreadable = false
      end

      def binding = @participant.binding

      def commit(change)
        @participant.commit(change)
        return unless change.kind == @stage && !@faulted
        @faulted = @unreadable = true
        raise IOError, "Case archive participant reply was lost"
      end

      def guard_change(change, scope)
        if @unreadable
          @unreadable = false
          raise IOError, "Case archive immediate readback unavailable"
        end
        @participant.guard_change(change, scope)
      end

      def change_evidence(change, scope) = @participant.change_evidence(change, scope)
    end

    # This fixture supplies deterministic Provider responses without HTTP.
    def self.run(version:, stage: nil, timeout: 2)
      adapter = Adapter.new
      Phronomy.configure { |configuration| configuration.llm_adapter = adapter }
      session = ParticipantApplication.open_session
      if stage
        session.fetch(:config)[:phronomy_execution_participant] =
          LostReplyParticipant.new(session.fetch(:participant), stage: stage)
      end
      work = ParticipantApplication.run_example("Prepare case-42 report",
        version: version, session: session, timeout: timeout)
      {work: work, adapter: adapter}
    end
  end
end
```

## Behavioral contract and verification

The executable fixture and application specification verify public behavior on
the original Runtime, including persistence facts, original Task state, retained
capability and local custody. Private registry observations and fault injection
are confined to the specification and are not application dependencies.

For example, after a terminal save becomes unobservable, the specification checks
that a later unavailable result preserves both admission and session, that the
computed report remains captured, and that reconciliation and retry do not add
Provider, Tool or participant calls.

| Path | Required behavior |
| --- | --- |
| Normal Before and After | Same report, two Provider calls, one Tool call, two dispatch participation calls and one terminal participation call; explicit history release and unload succeed. |
| Save rolled back or committed, immediate proof unreadable | Original observation closes with the existing typed diagnostic; exact capability, session and admission remain. |
| Original worker returned an unconfirmed save, with no complete retained proof | Reconciliation and retry return unavailable with a reason; no callback, Provider or Tool replay and no successful cleanup claim. A positive late terminal-worker result is a separate confirmation path, subject to current custody and physical completion. |
| Complete immediate post proof | Adopt the saved outcome once and retain normal execution behavior. |
| Host wait timeout | Task and physical work remain distinct; a later normal observation can complete. |
| Cancelled observer and refused late result delivery | The cancelled observer stays closed; fresh dispatch needs current domain proof, including a participant with no extension metadata; confirmed terminal work can be applied without replaying the old observer. |
| Approval and coordination waits | Preserve their distinct logical states, original cancellation facts and caller errors; resolving a save owner is not completing the logical job. |
| Ordinary failure or cancellation | Preserve the stored business result and release local execution custody after confirmed termination. |

The comparison uses seven complete source units. Concatenate shared setup,
Before start, After start, Before observation, After observation and driver with
one newline between units as `application.rb`; put the final fixture beside it
as `offline_fixture.rb`. These are the exact files under
`spec/fixtures/synchronous_participant/`. The application specification is
`spec/phronomy/agent/synchronous_participant_application_spec.rb`.

Baseline characterization uses commit
`ba0ee79c90298895e991f8b295772513c6237233`: one normal success and two intentional
uncertain-save gaps. That is not three successful recovery cases. Candidate
execution evidence binds the complete source, fixture and specifications to the
reviewed inputs. The development records remain separate from final acceptance.
These in-memory and deterministic tests do not prove arbitrary participants,
all storage backends, process-loss recovery or stopped-Runtime management.

The benefit is consistent observation and responsibility handling across failure
paths. Application history policy, unsupported recovery handling and later
operational decisions remain explicit. This change does not claim fewer
application lines or a universal retry API.
