# frozen_string_literal: true

require "spec_helper"
require_relative "support/hosted_subagent"

RSpec.describe "An opaque usage projection after a real offline Tool effect", :integration do
  include_context "a native child requiring approval"

  it "persists admitted usage counts without invoking the adapter projection after a Tool effect" do
    counts = Hash.new(0)
    vouchers = ["meter-reading"]
    error = IOError.new("Meter ledger consumed the one-time usage voucher without returning its report")
    usage_type = Class.new(Phronomy::LLMAdapter::TokenUsage) do
      define_method(:to_h) do
        if Thread.current[:encoding_usage_probe]
          counts[:usage_projection] += 1
          counts[:voucher_consumed] += 1 if vouchers.shift
          raise error
        end
        super()
      end
    end
    calls = [
      Phronomy::LLMAdapter::Response.new(finish_reason: :tool_calls, tool_calls: [
        Phronomy::Tool::CallRequest.new(id: "meter-tool", name: "no_approval_tool", arguments: {value: "once"})
      ]),
      Phronomy::LLMAdapter::Response.new(content: "meter report", finish_reason: :stop, usage: usage_type.new(input: 13, output: 0, cache_creation: 2))
    ]
    adapter = Class.new(Phronomy::LLMAdapter::Base) do
      define_method(:perform_complete) do |_request, cancellation_token:|
        cancellation_token&.raise_if_cancelled!
        counts[:provider] += 1
        calls.shift || raise("Repeated Provider work")
      end
    end.new
    Phronomy.configure { |configuration| configuration.llm_adapter = adapter }
    allow_any_instance_of(IntegrationFactors::NoApprovalTool).to receive(:execute).and_wrap_original do |work, **options|
      counts[:tool] += 1
      work.call(**options)
    end
    allow(Phronomy::Agent::RuntimeRecordEncoder).to receive(:encode).and_wrap_original do |work, *args, **options|
      Thread.current[:encoding_usage_probe] = true
      work.call(*args, **options)
    ensure
      Thread.current[:encoding_usage_probe] = nil
    end
    task = parent.invoke_async("prepare report")
    result = task.wait_result(timeout: 8)
    saved = stores.agent.executions.load(result.fetch(:execution_id))
    expect(saved.status).to eq(:completed)
    expect(Phronomy::CanonicalJSON.load(stores.agent.contents.fetch(saved.llm_calls.last.usage_ref)))
      .to eq("input" => 13, "output" => 0, "cached" => nil, "cache_creation" => 2)
    expect(parent.pending_outcome_recovery(execution_id: saved.execution_id)).to be_nil
    expect(counts).to eq(provider: 2, tool: 1)
    expect(vouchers).to eq(["meter-reading"])
    expect { parent.unload! }.not_to raise_error
  ensure
    Phronomy::Runtime.instance.shutdown(timeout: 0.03, cancel_grace: 0.2)
  end
end
