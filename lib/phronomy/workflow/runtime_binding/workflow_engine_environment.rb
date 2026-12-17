# frozen_string_literal: true

module Phronomy
  # Connects one compiled Workflow to its owning Runtime. Construction and
  # transition compilation do not start workers or register execution state.
  # @api private
  class WorkflowEngineEnvironment < WorkflowExecutionEnvironment
    def initialize(runtime: Phronomy::Runtime.instance, receivers: Phronomy::EventLoopReceiver::Registry.new(runtime: runtime))
      @receivers = receivers
      @runtime = runtime
      @submitter = Phronomy::ExecutionBinding.new(runtime: runtime)
    end

    def receiver
      target = @receivers.fetch_or_register(WorkflowEngineReceiver)
      # Shutdown reports expose this key independently of the delivery target.
      @runtime.__shutdown_participant(key: WorkflowExecutionRegistry) ||
        @runtime.__register_shutdown_participant(key: WorkflowExecutionRegistry, participant: target)
    end

    def existing_receiver = @receivers.find(WorkflowEngineReceiver)
    def executing? = @runtime.event_loop_current?

    def supports_submission_rejection? = true

    def submit(**options, &operation)
      @submitter.submit(**options, &operation)
    end

    def compile_transitions(**definition)
      WorkflowPhaseMachineBuilder.new(**definition).build
    end

    def build_session(entry_actions:, persist: nil, task_execution: nil, **options)
      # Preserve nil/scalar results: initial entry must not re-adopt metadata
      # unless the application actually returns a context.
      initial_actions = entry_actions.to_h do |state_name, callbacks|
        [state_name, callbacks.map { |callback| ->(context) { WorkflowActionRules.entry(callback, context, state_name) } }]
      end
      klass = task_execution ? Phronomy::WorkflowTaskSession : Phronomy::FSMSession
      options = options.merge(task_execution: task_execution) if task_execution
      klass.new(**options, entry_actions: initial_actions, event_loop: @runtime.event_loop,
        terminal_policy: persist && WorkflowTerminalPolicy.new(persist: persist))
    end

    def register_observed_session(session, name:, &on_complete)
      source = Phronomy::AsyncResult.deferred(name: name)
      source.on_complete(&on_complete)
      register_session(session, completion: source)
    end

    def register_session(session, completion:)
      target = receiver
      @runtime.event_loop.register(session, completion: completion, receiver: target, retirement_handlers: {
        adopt: target.registry.method(:adopt_retirement),
        acknowledge: target.registry.method(:acknowledge_retained_retirement),
        stopped_owner: target.registry.method(:stopped_terminal_owner_locked)
      })
    end

    def retire_session(fsm_session_id:, error:)
      @runtime.__event_loop_if_initialized&.post(Phronomy::Event.new(
        type: :recovery_required, target_id: Phronomy::EventLoop::SYSTEM_CHANNEL_ID,
        payload: {fsm_session_id: fsm_session_id, error: error}
      )) || false
    end

    def subscribe_cancellation(token, &callback)
      subscriptions = Phronomy::Concurrency::ResultSubscriptions.new
      subscriptions.cancellation(token, &callback)
      remaining = token.remaining_monotonic_seconds
      if remaining && !token.cancelled?
        timer = @runtime.timer_queue
        timer.schedule(seconds: remaining, &callback)
        subscriptions.add { timer.cancel(callback) }
      end
      subscriptions
    rescue
      subscriptions&.close
      raise
    end
  end
end
