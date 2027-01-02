# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Workflow completion phase" do
  let(:context_class) do
    Class.new do
      include Phronomy::WorkflowContext

      field :value
    end
  end

  before { stub_const("Phronomy::FSMProtocol::FINISH", :internal_terminal) }

  it "finishes a state without outgoing transitions using the Workflow phase" do
    workflow = Phronomy::Workflow.define(context_class) do
      initial :done
      state :done
    end
    result = workflow.invoke({})
    expect(result.phase).to eq(:__end__)
    expect(result).not_to be_halted
  end

  it "uses the same phase when a task session finishes" do
    workflow = Phronomy::Workflow.define(context_class) do
      initial :work
      task_state :work, start: ->(_) { Phronomy::AsyncResult.completed(7) },
        apply: ->(context, value) { context.merge(value: value) }
      transition from: :work, to: :__finish__
    end
    result = workflow.invoke({})
    expect(result.value).to eq(7)
    expect(result.phase).to eq(:__end__)
    expect(result).not_to be_halted
  end

  it "delivers the Workflow phase even when the replacement context implements its own metadata hook" do
    replacement = Class.new do
      attr_reader :phase, :workflow_instance_id

      def set_graph_metadata(workflow_instance_id: nil, phase: nil)
        @workflow_instance_id = workflow_instance_id if workflow_instance_id
        @phase = phase if phase
        self
      end

      def to_h = {value: 7}
    end
    repository = Phronomy::PersistenceComposition.in_memory.workflow
    workflow = Phronomy::Workflow.define(context_class, persistence: repository) do
      initial :start
      state :start
      state :done
      transition from: :start, to: :done, action: ->(_) { replacement.new }
      transition from: :done, to: :__finish__
    end
    result = workflow.invoke({}, config: {workflow_instance_id: "replacement"})
    expect(result).to be_a(replacement)
    expect(result.workflow_instance_id).to eq("replacement")
    expect(result.phase).to eq(:__end__)
    expect(repository.load("replacement").fetch(:snapshot).fetch("phase")).to eq("__end__")
  end
end
