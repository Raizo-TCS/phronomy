# frozen_string_literal: true

require "spec_helper"
require_relative "support/hosted_subagent"

RSpec.describe "An opaque diagnostic projection after a real offline Tool effect", :integration do
  include_context "a native child requiring approval"

  it "commits the known failure when a one-shot diagnostic is unavailable" do
    counts = Hash.new(0)
    missing = IOError.new("Audit device consumed its response but returned no diagnostic")
    reports = ["audit-1"]
    error_type = Class.new(Phronomy::Error) do
      define_method(:message) do
        if Thread.current[:encoding_failure_probe]
          counts[:diagnostic_projection] += 1
          counts[:report_consumed] += 1 if reports.shift
          raise missing
        end
        super()
      end
    end
    stub_const("NativeProbeLedgerFailure", error_type)
    business_error = error_type.new("Unavailable ledger report", code: "ledger.report")
    response = Phronomy::LLMAdapter::Response.new(finish_reason: :tool_calls, tool_calls: [
      Phronomy::Tool::CallRequest.new(id: "audit-tool", name: "no_approval_tool", arguments: {value: "once"})
    ])
    adapter = Class.new(Phronomy::LLMAdapter::Base) do
      define_method(:perform_complete) do |_request, cancellation_token:|
        cancellation_token&.raise_if_cancelled!
        counts[:provider] += 1
        next response if counts[:provider] == 1
        raise business_error
      end
    end.new
    Phronomy.configure { |configuration| configuration.llm_adapter = adapter }
    allow_any_instance_of(IntegrationFactors::NoApprovalTool).to receive(:execute).and_wrap_original do |work, **options|
      counts[:tool] += 1
      work.call(**options)
    end
    allow_any_instance_of(Phronomy::Agent::ExecutionOutcomeCommitter).to receive(:encode_failure).and_wrap_original do |work, *args|
      Thread.current[:encoding_failure_probe] = true
      work.call(*args)
    ensure
      Thread.current[:encoding_failure_probe] = nil
    end
    original = parent.invoke_async("prepare report")
    original_failure = nil
    expect { original.wait_result(timeout: 8) }.to raise_error(error_type) { |raised| original_failure = raised }
    expect(original_failure).to equal(business_error)

    execution_id = stores.agent.executions.list(parent.agent_id).first.execution_id
    saved = stores.agent.executions.load(execution_id)
    expect(saved.status).to eq(:failed)
    expect(saved.terminal_reason).to eq("NativeProbeLedgerFailure")
    diagnostic = {"class" => "NativeProbeLedgerFailure", "diagnostic_status" => "unavailable"}
    expect(Phronomy::CanonicalJSON.load(stores.agent.contents.fetch(saved.error_ref))).to eq(diagnostic)
    expect(saved.llm_calls.last.error_ref).to eq(saved.error_ref)
    expect(parent.pending_outcome_recovery(execution_id: execution_id)).to be_nil
    expect(counts).to eq(provider: 2, tool: 1, diagnostic_projection: 1, report_consumed: 1)
    expect { parent.unload! }.not_to raise_error
  ensure
    Phronomy::Runtime.instance.shutdown(timeout: 0.03, cancel_grace: 0.2)
  end
end
