# frozen_string_literal: true

require "securerandom"
require "weakref"

module Phronomy
  module Agent
    # Owns one accepted Agent outcome save and its recovery observations.
    # Workers publish facts into mailboxes; only the captured EventLoop may apply
    # them. A closed observer never relinquishes the accepted Agent execution.
    # @api private
    class OutcomeRecoveryOperation
      Observe = Data.define(:operation, :observer, :kind)
      Ready = Data.define(:operation, :attempt_id)

      attr_reader :agent, :coordinator, :environment, :agent_id, :execution_id, :fsm_session_id,
        :expected_execution_revision, :recovery_id, :recovery, :command, :delivery, :live_execution_before, :admission_token

      def initialize(agent:, coordinator:, environment:, command:, delivery:, committer:, admission_token: nil)
        @agent = agent
        @agent_reference = WeakRef.new(agent)
        @receiver = environment.receiver
        @coordinator, @environment, @registry = coordinator, environment, @receiver.registry
        @persistence, @committer = agent.persistence, committer
        @command, @delivery, @admission_token = command, delivery, admission_token
        @agent_id, @execution_id = agent.agent_id.to_s.freeze, command.execution_id
        # Suspension adds the completed Tool batch to the durable command. Its
        # exact local pre-state is the still-installed execution, before staging.
        @live_execution_before = @registry.agent_execution_state(@execution_id)&.execution
        @fsm_session_id, @expected_execution_revision = command.fsm_session_id, command.expected_execution_revision
        @recovery_id = SecureRandom.uuid.freeze
        @recovery = recovery_class.send(:new, self)
        @mutex = Mutex.new
        @attempts = Phronomy::RetainedAttempts.new(mutex: @mutex)
        @original_waiters = [delivery.result_task]
        @evidence = @planning = @preparation = @prepared_input = @intended = @confirmation = @execution_observation = @captured_observation = nil
        @saved_outcome = @approval_request = @suspension_task = nil
        @original_error = @last_error = nil
        @uncertain = @captured_cancellation_requested = false
        @save_delivery = :pending
        @waiting_observers = []
        @submission_state = :unknown
        @application_state, @ownership_state = :pending, :retained
      end

      def recovery_kind = :outcome

      def captured_cancellation_requested?
        @mutex.synchronize do
          @evidence&.after&.fetch(0)&.fetch(4) == true || @captured_cancellation_requested ||
            @intended&.execution&.metadata&.fetch("cancellation_requested", false) == true
        end
      end

      # A recovered wait cannot bind cancellation to its already-closed caller.
      # This private task follows the still-owned logical execution instead.
      def suspension_task
        @mutex.synchronize do
          @suspension_task ||= Phronomy::AsyncResult.deferred(name: "recovered-approval-wait:#{recovery_id}")
        end
      end

      def belongs_to?(candidate)
        @agent_reference.__getobj__.equal?(candidate)
      rescue WeakRef::RefError
        false
      end

      def pending?
        @mutex.synchronize { @uncertain && @ownership_state == :retained }
      end

      def new_stopped_recipient
        transfer = @mutex.synchronize do
          @stopped_transfer ||= Phronomy::StoppedTerminalCustody.send(:build_transfer, owner: self, mutex: @mutex,
            prepare_locked: method(:stopped_transfer_receiver_locked!),
            verify_locked: method(:verify_stopped_transfer_locked!), read: method(:read_stopped_terminal))
        end
        transfer.new_recipient
      end

      def output_text_required?
        @mutex.synchronize { @ownership_state == :retained && @preparation.is_a?(OutcomeTextProjection) && @preparation.missing? }
      end

      def supply_output_text(expected_revision:, text:)
        unless Integer === expected_revision && expected_execution_revision == expected_revision
          raise ArgumentError, "Supplied outcome revision does not identify this retained execution"
        end
        raise ArgumentError, "Supplied outcome must be text" unless String === text
        value = String.new(text).encode(Encoding::UTF_8).freeze
        raise ArgumentError, "Supplied outcome must be valid UTF-8 text" unless value.valid_encoding?
        @mutex.synchronize do
          unless @uncertain && @ownership_state == :retained && @preparation.is_a?(OutcomeTextProjection) &&
              @attempts.quiescent_locked? && !@attempts.active_snapshot_locked
            raise Phronomy::Error, "This retained outcome cannot accept a text projection now"
          end
          @preparation.supply(value)
        end
      end

      def applied?
        @mutex.synchronize { @application_state == :applied }
      end

      def released?
        @mutex.synchronize { @ownership_state == :released }
      end

      def ordinary_delivery?
        @mutex.synchronize { !@uncertain }
      end

      def application_applied!
        @mutex.synchronize { @application_state = :applied }
      end

      def release_permitted?
        @mutex.synchronize do
          @application_state == :applied && @attempts.quiescent_locked?
        end
      end

      def released
        @mutex.synchronize do
          @ownership_state = :released
          @agent = @coordinator = @environment = @receiver = @registry = @persistence = @committer = nil
          @command = @delivery = @intended = @evidence = @planning = @preparation = @prepared_input = @suspension_task = @live_execution_before = @admission_token = @captured_observation = nil
          @attempts.release_references_locked(nil)
          @original_waiters = []
          @original_error = @last_error = nil
        end
      end

      def start
        @registry.retain_terminal_operation(self)
        task = submit_terminal_worker(nil)
        watch(nil)
        self
      rescue => error
        if task
          mark_uncertain_on_owner(error)
        else
          @mutex.synchronize do
            @attempts.submission_failed_locked(nil, error, refused: @submission_state == :not_admitted)
          end
          signal(nil)
        end
        self
      end

      def observe(kind = :reconcile)
        raise ArgumentError, "unsupported Agent #{recovery_kind} recovery operation" unless %i[reconcile retry submission].include?(kind)
        observer = Phronomy::AsyncResult.deferred(name: "agent-#{recovery_kind}-#{kind}:#{@recovery_id}")
        @attempts.register(observer)
        receiver, settled = @mutex.synchronize { [@receiver, @stopped_transfer&.receipt_locked || @ownership_state == :released] }
        if settled
          observer.complete(build_result)
        elsif !receiver || !receiver.post(Observe.new(operation: self, observer: observer, kind: kind),
          completion: delivery_observer(observer))
          observer.complete(unavailable_result(Phronomy::RuntimeShutdownError.new("Original Agent owner is unavailable")))
        end
        observer
      rescue => error
        observer&.complete(unavailable_result(error))
        observer || raise
      end

      def shutdown(error)
        failure = fail_original(error)
        observers = @attempts.observers
        observers.each { |observer| observer.complete(unavailable_result(error)) }
        failure
      end

      def deliver(message)
        case message
        when Observe then observe_on_owner(message.observer, message.kind)
        when Ready
          message.attempt_id ? finish_attempt(message.attempt_id) : deliver_initial
        else
          raise Phronomy::Error, "unsupported Agent #{recovery_kind} recovery message"
        end
      end

      # Safe outside EventLoop: only the original observation is settled here.
      # Registry ownership and live execution state remain untouched.
      def fail_original(error)
        task, failure = @mutex.synchronize do
          @uncertain = true
          @last_error = error
          @original_error ||= error
          [@delivery&.result_task, diagnostic_locked(error)]
        end
        task&.fail(failure)
        acknowledge_original_if_quiet
        failure
      end

      # Cancellation is a command in its own right. Never convert a read-only
      # reconciliation or a persistence-only retry into a different write.
      def request_wait_cancellation
        return unless @command&.standalone_approval_wait?
        @cancel_wait = true
        progress_wait_cancellation
      end

      # An observation can fail before Engine has acknowledged the transfer.
      # This field is accessed only on the original serial owner.
      def await_transfer(policy, error)
        @pending_transfer = policy
        mark_uncertain_on_owner(error)
        @waiting_observers.shift(@waiting_observers.size).each do |observer, _kind|
          observer.complete(unavailable_result(error))
        end
      end

      def confirm_transfer(policy)
        return unless @pending_transfer.equal?(policy)
        @pending_transfer = nil
        @save_delivery = :finished
        progress_wait_cancellation
        true
      end

      def retain_original_waiters(waiters)
        @mutex.synchronize { @original_waiters |= waiters }
        acknowledge_original_if_quiet
      end

      private

      def progress_wait_cancellation
        return unless @cancel_wait && @save_delivery == :finished && @registry&.owns_terminal_operation?(self)
        return unless @registry.agent_execution_quiescent?(execution_id)
        ready = @mutex.synchronize do
          @uncertain && !@confirmation && @evidence&.first_standalone_wait? &&
            @attempts.quiescent_locked? && !@attempts.active_snapshot_locked
        end
        return unless ready

        @cancel_wait = false
        observer = Phronomy::AsyncResult.deferred(name: "agent-cancel-wait:#{recovery_id}")
        begin_recovery_attempt(observer, :cancel_wait)
      end

      def acknowledge_original_if_quiet
        waiters = @mutex.synchronize { (@uncertain && @attempts.snapshot_locked(nil)[:physical]) ? @original_waiters.dup : [] }
        waiters.each { |task| task.finish_operation! if task.respond_to?(:finish_operation!) }
      end

      def submit_terminal_worker(id)
        @mutex.synchronize { @submission_state = :unknown }
        refusal = lambda do |_error|
          @mutex.synchronize { @attempts.submission_rejected_locked(id) }
        end
        task = Phronomy::Execution.submit_with_rejection_evidence(@environment, admission: :immediate, on_rejected: refusal) do
          @mutex.synchronize do
            @submission_state = :admitted
            @attempts.worker_started_locked(id)
          end
          result = @committer.commit_outcome(@command,
            on_evidence: method(:capture_evidence), on_outcome: method(:capture_outcome),
            on_prepared: method(:capture_prepared_input), on_preparation: method(:capture_preparation),
            on_planning: method(:capture_planning),
            on_observation: method(:capture_observation))
          if @command.standalone_approval_wait? && result.type == :suspended
            # The durable request can precede delivery of its owner signal.
            cancelled = @persistence.cancellation_requested?(agent_id: agent_id, execution_id: execution_id)
            @mutex.synchronize { @captured_cancellation_requested ||= cancelled }
          end
          capture_worker(id, result, nil)
          result
        rescue Exception => error # rubocop:disable Lint/RescueException
          capture_worker(id, nil, error)
          raise
        end
        # An admitted queued task consumes authority even before its block starts.
        @mutex.synchronize do
          @submission_state = :admitted
          @attempts.task_returned_locked(id, task)
        end
        task
      rescue => error
        @mutex.synchronize do
          slot = @attempts.snapshot_locked(id)
          if slot
            proven_refusal = slot[:rejection_confirmed] && !slot[:started] && @submission_state != :admitted
            @submission_state = :not_admitted if proven_refusal
            @attempts.submission_failed_locked(id, error, refused: proven_refusal)
          end
        end
        raise
      end

      def capture_evidence(value)
        @mutex.synchronize { @evidence = value }
      end

      def capture_prepared_input(value)
        @mutex.synchronize do
          if @prepared_input && !@prepared_input.equal?(value)
            raise Phronomy::Error, "Agent outcome cannot replace its complete captured proposal"
          end
          @prepared_input = value
          @intended = value.values.fetch(:result)
        end
      end

      def capture_planning(value)
        @mutex.synchronize { @planning = value }
      end

      def capture_preparation(value)
        @mutex.synchronize do
          if @preparation && !@preparation.equal?(value)
            raise Phronomy::Error, "Agent outcome cannot replace its staged preparation"
          end
          @preparation = value
          @planning = nil
        end
      end

      # Readback and captured-write retry own the same physical lane as first
      # submission. A lost handle cannot establish that their work was refused.
      # This fact belongs to the attempt; it does not change submission_state,
      # which describes the original terminal worker's admission.
      def submit_recovery_worker(id, &work)
        @attempts.submit(id, submitter: @environment,
          missing_handle_message: "Agent #{recovery_kind} recovery submission returned no task handle", &work)
      end

      def capture_observation(value, cancellation_requested:)
        @mutex.synchronize do
          @captured_observation = value
          @captured_cancellation_requested = cancellation_requested == true
        end
      end

      def capture_outcome(value)
        @mutex.synchronize { @intended = value }
      end

      def capture_worker(id, result, error)
        @mutex.synchronize do
          return unless @attempts.record_worker_locked(id, result, error)
          @original_error ||= error if id.nil?
        end
      end

      def watch(id)
        @attempts.watch(id) do |event|
          acknowledge_original_if_quiet if id.nil? && event == :physical
          signal(id)
        end
      end

      def refresh_attempt(id)
        acknowledge_original_if_quiet if @attempts.refresh(id) && id.nil?
      end

      def signal(id)
        receiver = @mutex.synchronize { @receiver }
        return unless receiver
        return if receiver.post(Ready.new(operation: self, attempt_id: id))
        delivery_failed(id, Phronomy::RuntimeShutdownError.new("Agent owner rejected terminal evidence"))
      rescue => error
        delivery_failed(id, error)
      end

      def delivery_failed(id, error)
        return fail_original(error) unless id
        observers = @mutex.synchronize do
          @attempts.take_observers_locked(id)
        end
        observers.each { |observer| observer.complete(unavailable_result(error)) }
      end

      def delivery_observer(observer)
        Phronomy::AsyncResult.deferred(name: "agent-#{recovery_kind}-delivery:#{@recovery_id}").tap do |delivery|
          delivery.on_complete do |_value, error|
            observer.complete(unavailable_result(error)) if error
          end
        end
      end

      def deliver_initial
        refresh_attempt(nil)
        slot, uncertain = @mutex.synchronize { [@attempts.snapshot_locked(nil), @uncertain] }
        return unless slot[:logical]
        return progress_wait_cancellation unless @save_delivery == :pending && !released?
        return if !slot[:physical] && !slot[:error] && !uncertain
        error = slot[:error]
        error ||= @last_error || Phronomy::Error.new("Agent #{recovery_kind} save requires explicit recovery") if uncertain
        @save_delivery = :publishing
        @environment.publish_save(@command, error) do |delivery_error|
          publish_initial(slot, error || delivery_error)
        end
      rescue => error
        mark_uncertain_on_owner(error)
      end

      def publish_initial(slot, error)
        @save_delivery = :finished
        return mark_uncertain_on_owner(error) if error
        remember_post(slot[:result])
        apply_confirmation
      rescue => error
        mark_uncertain_on_owner(error)
      ensure
        @waiting_observers.shift(@waiting_observers.size).each do |observer, kind|
          observe_on_owner(observer, kind)
        end
      end

      def mark_uncertain_on_owner(error)
        failure = fail_original(error)
        coordinator = @mutex.synchronize { @coordinator }
        coordinator&.send(:terminal_recovery_failed_on_event_loop, self, failure)
        progress_wait_cancellation
        failure
      end

      def observe_on_owner(observer, kind)
        return if observer.done?
        refresh_attempt(nil)
        registry, released, physical, active = @mutex.synchronize do
          [@registry, @ownership_state == :released, @attempts.snapshot_locked(nil)[:physical], @attempts.active_snapshot_locked]
        end
        return observer.complete(build_result) if released
        unless registry&.owns_terminal_operation?(self)
          return observer.complete(unavailable_result(Phronomy::Error.new("Agent #{recovery_kind} recovery owner no longer matches")))
        end
        if @pending_transfer
          @pending_transfer.request_transfer
          return observer.complete(unavailable_result(Phronomy::Error.new("Session retirement is not confirmed")))
        end
        unless physical
          return observer.complete(unavailable_result(Phronomy::Error.new("Original Agent save is still physically active")))
        end
        # The original Ready may have been refused. Even then, observe the
        # session's completion or transfer before applying a recovered result.
        unless @save_delivery == :finished
          @waiting_observers << [observer, kind]
          return deliver_initial
        end
        return observe_active_attempt(observer, active, kind) if active
        if @mutex.synchronize { @confirmation == :committed }
          return observer.complete(apply_confirmation)
        end
        # A successful late worker result is stronger than its abandoned task.
        outcome = @mutex.synchronize do
          initial = @attempts.snapshot_locked(nil)
          initial[:physical] && initial[:result]
        end
        if outcome
          remember_post(outcome)
          return observer.complete(apply_confirmation)
        end
        if kind == :submission
          unless @mutex.synchronize { @submission_state == :not_admitted }
            return observer.complete(unavailable_result(Phronomy::Error.new("Agent #{recovery_kind} submission was not authoritatively refused")))
          end
          return begin_submission_retry(observer)
        end
        begin_recovery_attempt(observer, kind)
      rescue => error
        observer.complete(unavailable_result(error))
      end

      def observe_active_attempt(observer, active, kind)
        if active[:admission_unknown]
          return observer.complete(unavailable_result(active[:error] || Phronomy::Error.new("Agent #{recovery_kind} submission has no authoritative admission receipt")))
        end
        if active[:watch_error]
          refresh_attempt(active[:id])
          active = @mutex.synchronize { @attempts.snapshot_locked(active[:id]) }
          completion_observable = active && ((active[:logical] && active[:physical]) || active[:physical_watch])
          return observer.complete(unavailable_result(active&.fetch(:watch_error))) unless completion_observable
        end
        if active[:kind] != kind
          return observer.complete(unavailable_result(Phronomy::Error.new("A different Agent #{recovery_kind} recovery operation is physically active")))
        end
        @mutex.synchronize { @attempts.join_locked(active[:id], observer: observer) }
        finish_attempt(active[:id])
        nil
      end

      def begin_recovery_attempt(observer, kind)
        evidence, prepared_input, preparation, planning, persistence = @mutex.synchronize do
          [@evidence, @prepared_input, @preparation, @planning, @persistence]
        end
        unless evidence || prepared_input || preparation || planning
          message = if @command.wiring[:phronomy_execution_participant]
            "Synchronous participant has no supported retained outcome proof; callback replay is unavailable"
          else
            "Agent #{recovery_kind} save has no complete captured proposal"
          end
          return observer.complete(unavailable_result(Phronomy::Error.new(message)))
        end
        id = Object.new.freeze
        @mutex.synchronize do
          @attempts.reserve_locked(id, kind: kind, observer: observer)
        end
        task = submit_recovery_worker(id) do
          # The prefix has no encoded proposal. Reconciliation may inspect its
          # guarded source; only an explicit retry may start the first decision.
          next planning.reconcile(persistence: persistence) if planning && kind == :reconcile
          unless evidence
            unless prepared_input
              prepared_input = (preparation || planning).materialize(persistence: persistence)
              capture_prepared_input(prepared_input)
            end
            evidence = prepared_input.materialize(persistence: persistence)
            raise Phronomy::Error, "Complete Agent outcome proposal could not construct its persistence proof" unless evidence
            capture_evidence(evidence)
          end
          if kind == :cancel_wait
            next evidence.cancel_wait(persistence: persistence, command: @command, committer: @committer) do |proof, outcome|
              # From this point, even a lost commit reply refers to the new
              # cancellation. A later retry may replay only these exact bytes.
              @mutex.synchronize do
                @evidence = proof
                @intended = outcome
              end
            end
          end
          evidence.public_send(kind, persistence: persistence, original_error: @original_error)
        end
        watch(id)
      rescue => error
        if task || (id && @mutex.synchronize { @attempts.snapshot_locked(id)&.fetch(:admission_unknown) })
          delivery_failed(id, error)
        else
          observers = @attempts.retire(defined?(id) && id)
          (observers.empty? ? [observer] : observers).each { |item| item.complete(unavailable_result(error)) }
        end
      end

      def begin_submission_retry(observer)
        id = Object.new.freeze
        @mutex.synchronize do
          @attempts.reserve_locked(id, kind: :submission, observer: observer)
        end
        task = submit_terminal_worker(id)
        watch(id)
      rescue => error
        if task || @mutex.synchronize { @attempts.snapshot_locked(id)&.fetch(:admission_unknown) }
          # A returned handle can be polled later. Without one, physical completion
          # remains unknown even if a hidden worker eventually publishes a value.
          delivery_failed(id, error)
        else
          @attempts.retire(id).each { |item| item.complete(unavailable_result(error)) }
        end
      end

      def finish_attempt(id)
        refresh_attempt(id)
        slot = @mutex.synchronize { @attempts.snapshot_locked(id) }
        return unless slot && slot[:logical] && slot[:physical]
        if slot[:error] && !slot[:error].is_a?(StandardError)
          @attempts.retire(id).each { |observer| observer.fail(slot[:error]) }
          return
        end
        result = slot[:result]
        observation = if slot[:kind] == :submission
          if result
            remember_post(result)
            apply_confirmation
          else
            unavailable_result(slot[:error] || Phronomy::Error.new("Agent #{recovery_kind} submission produced no confirmed outcome"))
          end
        elsif result&.disposition == :committed
          intended = @mutex.synchronize { @intended }
          if intended
            remember_post(intended)
            apply_confirmation
          else
            unavailable_result(Phronomy::Error.new("Agent #{recovery_kind} proof has no retained semantic outcome"))
          end
        elsif result&.disposition == :not_committed
          build_result(outcome: :confirmed_pre, error: result.read_error && diagnostic(result.read_error))
        else
          error = slot[:error] || result&.read_error
          build_result(outcome: error ? :unavailable : :unresolved, error: error && diagnostic(error))
        end
        @attempts.retire(id).each_with_index do |observer, index|
          observer.complete(index.zero? ? observation : build_result(outcome: observation.outcome, error: observation.error))
        end
      rescue => error
        @attempts.retire(id).each { |observer| observer.complete(unavailable_result(error)) }
      ensure
        progress_wait_cancellation
      end

      def remember_post(outcome)
        raise Phronomy::Error, "Agent #{recovery_kind} save returned no semantic outcome" unless outcome
        execution = outcome.execution
        observation = if execution.terminal?
          # The worker already decoded this observation from the exact captured
          # content. Publication must not revisit mutable output or exception code.
          @mutex.synchronize { @evidence&.outcome&.execution_observation || @captured_observation } ||
            raise(Phronomy::Error, "Agent #{recovery_kind} save has no captured execution observation")
        end
        @mutex.synchronize do
          @confirmation = :committed
          @intended = outcome
          @revision = execution.execution_revision
          @execution_observation = observation
          @saved_outcome = case outcome.type
          when :completed, :failed, :handed_off then :terminal
          when :coordination_wait then :coordination_wait
          when :suspended then :approval_wait
          else raise Phronomy::Error, "Unsupported captured outcome: #{outcome.type.inspect}"
          end
          @approval_request = outcome.approval_request if outcome.type == :suspended
        end
      end

      def apply_confirmation
        coordinator, outcome = @mutex.synchronize { [@coordinator, @intended] }
        return build_result if @mutex.synchronize { @ownership_state == :released }
        apply_to_owner(coordinator, outcome)
        build_result
      rescue => error
        mark_uncertain_on_owner(error)
        build_result(error: diagnostic(error))
      end

      def unavailable_result(error)
        build_result(outcome: :unavailable, error: diagnostic(error))
      end

      def build_result(outcome: nil, error: nil)
        state = @mutex.synchronize do
          [@confirmation, @application_state, @ownership_state, @revision, @execution_observation,
            @submission_state, @saved_outcome, @approval_request, @stopped_transfer&.receipt_locked]
        end
        confirmation, application, ownership, revision, execution, submission, saved_outcome, approval_request, stopped = state
        if stopped
          return recovery_result_class.new(recovery: @recovery, outcome: stopped.outcome,
            application_state: :pending, ownership_state: :transferred, revision: stopped.revision,
            execution: stopped.value, submission_state: :admitted, **receipt_details(:terminal, nil))
        end
        outcome = :confirmed_post if confirmation == :committed
        recovery_result_class.new(recovery: @recovery, outcome: outcome || :unavailable,
          application_state: application, ownership_state: ownership,
          revision: revision, execution: execution && ExecutionObservation.new(**execution.to_h),
          submission_state: submission, error: error, **receipt_details(saved_outcome, approval_request))
      end

      def stopped_transfer_receiver_locked!
        return @receiver if @receiver && @uncertain && @attempts.quiescent_locked?

        raise Phronomy::RuntimeShutdownError, "terminal custody is busy or has no physical completion proof"
      end

      def verify_stopped_transfer_locked!
        return if @attempts.quiescent_locked? && @ownership_state == :retained

        raise Phronomy::RuntimeShutdownError, "original terminal authority changed"
      end

      def read_stopped_terminal(retry_save:)
        raise Phronomy::Error, "stopped participant outcome recovery is read-only" if retry_save

        evidence, store, failure = stopped_read_context
        unless evidence&.outcome&.execution_observation&.terminal?
          raise Phronomy::Error, "stopped Agent outcome transfer requires complete terminal evidence"
        end
        proof = evidence.reconcile(persistence: store, original_error: failure, stopped_outcome: true)
        stopped_terminal_receipt_fields(evidence, proof)
      end

      def stopped_read_context
        @mutex.synchronize { [@evidence, @persistence, @original_error] }
      end

      def stopped_terminal_receipt_fields(evidence, proof)
        unless proof.disposition == :committed
          raise(proof.read_error || Phronomy::Error.new("original Agent terminal post-state is unconfirmed"))
        end
        {recovery_id: recovery_id, outcome: :confirmed_post,
         revision: evidence.outcome.execution.execution_revision, value: evidence.outcome.execution_observation, error: nil}
      end

      def recovery_class = OutcomeRecovery
      def recovery_result_class = OutcomeRecoveryResult
      def recovery_error_class = OutcomeRecoveryError

      def receipt_details(saved_outcome, approval_request) = {saved_outcome: saved_outcome, approval_request: approval_request}

      def apply_to_owner(coordinator, outcome)
        coordinator.send(:apply_retained_outcome_on_event_loop, self, outcome)
      end

      def diagnostic(error)
        @mutex.synchronize { diagnostic_locked(error) }
      end

      def diagnostic_locked(error)
        return error if error.is_a?(recovery_error_class) && error.recovery.equal?(@recovery)
        recovery_error_class.new(recovery: @recovery,
          error: error || Phronomy::Error.new("Agent #{recovery_kind} outcome requires reconciliation"),
          original_error: @original_error || error)
      end
    end
  end
end
