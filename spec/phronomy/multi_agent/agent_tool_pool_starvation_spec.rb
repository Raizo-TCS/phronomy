# frozen_string_literal: true

require "spec_helper"
require_relative "support/durable_coordination"

RSpec.describe "Agent-as-Tool blocking-pool independence" do
  include_context "durable coordination runtime"

  it "allows a reserved child and parent to complete with one blocking worker" do
    Phronomy.configure { |config| config.offload_pool_size = 1 }
    parent = parent_class.create(persistence: store.agent, coordination_store: store.multi_agent)
    llm = LLMStub.activate(responses: [LLMStub.tool_call_response("dispatch_to_worker", {input: "work"}), "child", "parent"])

    result = parent.invoke_async("plan").wait_result(timeout: 5)

    expect(result.fetch(:output)).to eq("parent")
    expect(llm.calls.size).to eq(3)
  end
end
