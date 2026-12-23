# frozen_string_literal: true

require_relative "../../common/managed_object"

module Phronomy
  module Agent
    # Registers ordinary and resumed Agent/Tool sessions on EventLoop.
    # ExecutionCoordinator owns admission and terminal persistence; this object
    # only wires the live sessions and reports their completion to that owner.
    # @api private
    class ExecutionSessionRunner
      include Phronomy::ManagedObject

      def initialize(environment:, on_complete:)
        @on_complete = on_complete
        @environment = environment
      end

      # A retained continuation prepares the same sessions as an immediate
      # resume, but owns their registration receipts and retry order.
      def self.each_approval_session(environment, invocation, parent_sink, approved:)
        invocation.tool_invocations.each do |child|
          event, phase = if child.awaiting_approval?
            [approved ? :approve : :reject, :awaiting_approval]
          elsif !approved && child.authorized?
            [:cancel, :authorized]
          end
          next unless event

          session = environment.build_tool_session(invocation: child,
            parent_sink: parent_sink, resume_event: event, resume_phase: phase)
          yield session, tool_completion(child, parent_sink)
        end
      end

      def self.tool_completion(child, parent_sink)
        Phronomy::AsyncResult.deferred(name: "tool-session:#{child.id}").on_complete do |_result, error|
          next unless error

          # EventLoop settles the Tool session inside the single-writer domain.
          child.mark_framework_failed!(error)
          parent_sink.post(:tool_failed, {tool_invocation_id: child.id})
        end
      end

      def register(session, result_task, source_name: "#{result_task.name}-source")
        assert_event_loop!
        finish = lambda do |invocation, error|
          @on_complete.call(
            execution_id: session.context.execution_id,
            result_task: result_task,
            invocation: invocation || session.context,
            error: error,
            fsm_session_id: session.id
          )
        end
        observer = session.context.save_boundary.observe(finish)
        @environment.register_observed_session(session, name: source_name, &observer)
        session
      end

      def resume(invocation, result_task, resume_event:, resume_phase:,
        source_name: "#{result_task.name}-source")
        assert_event_loop!
        session = @environment.build_agent_session(persist_outcome: true,
          invocation: invocation,
          resume_event: resume_event,
          resume_phase: resume_phase)
        @environment.registry.replace_agent_execution(
          invocation.execution_id,
          invocation: invocation,
          fsm_session_id: session.id
        )
        register(session, result_task, source_name: source_name)
      end

      def resume_approval(invocation, result_task, approved:, config:)
        assert_event_loop!
        invocation.merge_config!(config)
        invocation.begin_approval_resume!(approved: approved)
        parent = resume(invocation, result_task,
          resume_event: :resume, resume_phase: :suspended)
        self.class.each_approval_session(@environment, invocation, parent.event_sink,
          approved: approved) do |session, completion|
          @environment.register_session(session, completion: completion)
        end
      end

      def resume_framework_tools(invocation, result_task)
        assert_event_loop!
        parent = resume(invocation, result_task,
          resume_event: :resume, resume_phase: :suspended,
          source_name: "framework-tool-recovery-source")
        invocation.tool_invocations.select(&:authorized?).each do |child|
          session = @environment.build_tool_session(
            invocation: child,
            parent_sink: parent.event_sink,
            resume_event: :dispatch,
            resume_phase: :authorized
          )
          @environment.register_session(session, completion: self.class.tool_completion(child, parent.event_sink))
        end
      end

      private

      def assert_event_loop!
        return if @environment.executing?

        raise Phronomy::Error, "Agent session registration must run on EventLoop"
      end
    end
  end
end
