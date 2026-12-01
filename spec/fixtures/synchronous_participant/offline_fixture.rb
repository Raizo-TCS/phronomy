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
