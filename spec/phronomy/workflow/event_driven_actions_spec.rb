# frozen_string_literal: true

require "spec_helper"
require "timeout"

RSpec.describe "event-driven Workflow actions" do
  let(:context_class) do
    Class.new do
      include Phronomy::WorkflowContext

      field :request_id
      field :answer
      field :events, type: :append, default: -> { [] }

      def handle_fsm_event(event)
        case event.type
        when :generation_completed
          return :consume unless event.payload[:request_id] == request_id

          self.answer = event.payload[:answer]
          self.events = events + [:generation_completed]
        when :generation_failed
          self.events = events + [:generation_failed]
        end
        false
      end
    end
  end

  after do
    Phronomy.reset_runtime!
  rescue
    nil
  end

  it "starts offloaded work in entry and advances only from a later event" do
    entered = Queue.new
    workflow = nil

    workflow = Phronomy::Workflow.define(context_class) do
      initial :generating

      state :generating, action: ->(context) {
        entered << true
        op = Phronomy::Runtime.instance.offload.submit(on_full: :raise) { "generated answer" }
        request_id = context.request_id

        op.on_complete do |value, error|
          workflow.signal(
            workflow_instance_id: context.workflow_instance_id,
            event: error ? :generation_failed : :generation_completed,
            payload: {
              request_id: request_id,
              answer: value,
              error: error
            }
          )
        end

        context
      }

      state :completed

      transition(from: :generating, on: :generation_completed, to: :completed)
      transition(from: :generating, on: :generation_failed, to: :completed)
      transition from: :completed, to: :__finish__
    end

    task = workflow.invoke_async(
      {request_id: "request-1"},
      config: {workflow_instance_id: "workflow-1"}
    )
    Timeout.timeout(1) { entered.pop }

    result = task.wait_result
    expect(result.answer).to eq("generated answer")
    expect(result.events).to eq([:generation_completed])
  end

  it "rejects AsyncResult-returning entry actions instead of awaiting them" do
    workflow = Phronomy::Workflow.define(context_class) do
      initial :invalid

      state :invalid, action: ->(_context) {
        task = Phronomy::AsyncResult.new(name: "not-implicitly-awaited")
        Thread.new { task.complete("not implicitly awaited") }
        task
      }

      transition from: :invalid, to: :__finish__
    end

    expect { workflow.invoke({}) }
      .to raise_error(Phronomy::InvalidAsyncEntryActionError)
  end

  it "lets application context consume a stale correlated event" do
    entered = Queue.new
    probe_ack = Queue.new

    stale_context = Class.new do
      include Phronomy::WorkflowContext

      field :request_id
      field :answer
      field :events, type: :append, default: -> { [] }

      define_method(:handle_fsm_event) do |event|
        case event.type
        when :generation_completed
          return :consume unless event.payload[:request_id] == request_id

          self.answer = event.payload[:answer]
          self.events = events + [:generation_completed]
        when :probe
          probe_ack << true
          return :consume
        end
        false
      end
    end

    workflow = Phronomy::Workflow.define(stale_context) do
      initial :generating
      state :generating, action: ->(context) {
        entered << true
        context
      }
      state :completed

      transition(from: :generating, on: :generation_completed, to: :completed)
      transition from: :completed, to: :__finish__
    end

    task = workflow.invoke_async(
      {request_id: "current"},
      config: {workflow_instance_id: "workflow-stale"}
    )
    Timeout.timeout(1) { entered.pop }

    expect(
      workflow.signal(
        workflow_instance_id: "workflow-stale",
        event: :generation_completed,
        payload: {request_id: "old", answer: "stale"}
      )
    ).to be(true)

    Phronomy::WorkflowExecutionRegistry.for(Phronomy::Runtime.instance.event_loop).post_to_workflow(
      workflow_instance_id: "workflow-stale",
      event: :probe,
      payload: nil
    )
    Timeout.timeout(1) { probe_ack.pop }
    expect(task).not_to be_done

    workflow.signal(
      workflow_instance_id: "workflow-stale",
      event: :generation_completed,
      payload: {request_id: "current", answer: "fresh"}
    )

    expect(task.wait_result.answer).to eq("fresh")
  end
end
