# frozen_string_literal: true

require "spec_helper"
require_relative "../../integration/support/hosted_subagent"

RSpec.describe "Native outcome materialization through the original Runtime" do
  include_context "a native child requiring approval"

  before do
    @runtime = Phronomy::Runtime.instance
    @counts = Hash.new(0)
    @gates = []
    @read_count = 0
    @materialization_count = 0
    @fault = :once
  end

  after do
    @validation_trace&.disable
    @approval_trace&.disable
    @gates.each { |waiting| waiting.fetch(:release) << true }
    @runtime.shutdown(timeout: 0.03, cancel_grace: 0.2)
  end

  def result_of(task) = task.wait_result(timeout: 8)
  def take(queue) = Timeout.timeout(8) { queue.pop }

  def eventually
    Timeout.timeout(8) do
      loop do
        found = yield
        return found if found
        sleep 0.002
      end
    end
  end

  def gate
    {entered: Queue.new, release: Queue.new}.tap { |waiting| @gates << waiting }
  end

  def setup_report(fault: :once, child: false, structured: false)
    @fault = fault
    @agent = parent
    counts = @counts
    reply = structured ? '{"answer":"captured report"}' : "captured answer"
    replies = if child
      [Phronomy::LLMAdapter::Response.new(finish_reason: :tool_calls, tool_calls: [
        Phronomy::Tool::CallRequest.new(id: "report-child", name: "dispatch_to_worker", arguments: {input: "review once"})
      ]), Phronomy::LLMAdapter::Response.new(content: "child reviewed", finish_reason: :stop)]
    else
      [Phronomy::LLMAdapter::Response.new(finish_reason: :tool_calls, tool_calls: [
        Phronomy::Tool::CallRequest.new(id: "report-tool", name: "no_approval_tool", arguments: {value: "once"})
      ])]
    end
    replies << Phronomy::LLMAdapter::Response.new(content: reply, finish_reason: :stop)
    adapter = Class.new(Phronomy::LLMAdapter::Base) do
      define_method(:perform_complete) do |_request, cancellation_token:|
        cancellation_token&.raise_if_cancelled!
        counts[:provider] += 1
        replies.shift || raise("Unexpected Provider replay")
      end
    end.new
    Phronomy.configure { |configuration| configuration.llm_adapter = adapter }
    unless structured
      @output = Object.new
      @output.define_singleton_method(:to_s) do
        counts[:output_conversion] += 1
        "captured report"
      end
      @agent.add_output_filter(->(_text) { @output })
    end
    allow_any_instance_of(IntegrationFactors::NoApprovalTool).to receive(:execute).and_wrap_original do |original, **options|
      @counts[:tool] += 1
      original.call(**options)
    end
    allow(Phronomy::Agent::RuntimeRecordEncoder).to receive(:encode).and_wrap_original do |original, *args, **options|
      @counts[:encoder] += 1
      original.call(*args, **options)
    end
    @validation_trace = TracePoint.new(:call) do |trace|
      if trace.defined_class == Phronomy::Agent::OutputContract && trace.method_id == :validate
        counts[:validation] += 1
      end
    end
    @validation_trace.enable
    allow_any_instance_of(Phronomy::MultiAgent::DurableSubagentCoordinator).to receive(:prepare_native_change).and_wrap_original do |original, *args|
      @counts[:native_plan] += 1
      original.call(*args)
    end
    install_transcript_read_fault
  end

  # The real materializer selects and decodes the real journal. Only a read of
  # old persisted content fails; newly staged content still uses its overlay.
  def install_transcript_read_fault
    allow_any_instance_of(Phronomy::Agent::RuntimeInput).to receive(:materialize_transcript).and_wrap_original do |original, **options|
      selected = options.fetch(:root).agent_id == @agent.agent_id
      Thread.current[:outcome_materialization_parent] = selected
      @materialization_count += 1 if selected
      original.call(**options)
    ensure
      Thread.current[:outcome_materialization_parent] = nil
    end
    allow_any_instance_of(Phronomy::Persistence::ContentRepository).to receive(:fetch).and_wrap_original do |original, reference|
      if Thread.current[:outcome_materialization_parent]
        @read_count += 1
        waiting = if @read_count == 1
          @initial_gate
        else
          ((@read_count == 2) ? @recovery_gate : nil)
        end
        if waiting
          waiting.fetch(:entered) << true
          waiting.fetch(:release).pop
        end
        if @fault != :none && (@fault != :once || @read_count == 1)
          failure = case @fault
          when :missing then Phronomy::Persistence::NotFoundError
          when :corrupt then Phronomy::ContentStore::IntegrityError
          else IOError
          end
          raise failure, "Immutable report transcript content is unavailable"
        end
      end
      original.call(reference)
    end
  end

  def start_report(**options)
    @original = @agent.invoke_async("prepare the report once", **options)
  end

  # Encoding can use the String value without copying its application subclass.
  # A persistence proof must not need another semantic representation of it.
  def install_uncopyable_output
    counts = @counts
    value_class = Class.new(String) do
      define_method(:initialize_copy) do |_source|
        counts[:custom_copy] += 1
        raise IOError, "The application output must not be copied"
      end
    end
    value_class.new("captured report").tap do |text|
      @agent.add_output_filter(->(_output) { text })
    end
  end

  def setup_approval_conversion_failure(stage:, display: nil, native: true)
    worker, protected_tool = child_class, approval_tool
    klass = if native
      Class.new(Phronomy::MultiAgent::Orchestrator) do
        agent_definition id: "materialization-approval-scope", version: 1
        tools protected_tool => nil
        subagent :worker, worker
      end
    else
      worker
    end
    @agent = klass.create(**(native ? options : options.except(:coordination_store)))
    counts = @counts
    response = Phronomy::LLMAdapter::Response.new(finish_reason: :tool_calls, tool_calls: [
      Phronomy::Tool::CallRequest.new(id: "approval-call", name: "approval_required_tool", arguments: {query: "check once"})
    ])
    adapter = Class.new(Phronomy::LLMAdapter::Base) do
      define_method(:perform_complete) do |_request, cancellation_token:|
        cancellation_token&.raise_if_cancelled!
        counts[:provider] += 1
        raise "Unexpected Provider replay" if counts[:provider] > 1
        response
      end
    end.new
    Phronomy.configure { |configuration| configuration.llm_adapter = adapter }
    allow_any_instance_of(protected_tool).to receive(:execute) { raise "An approval was not granted" }
    if display
      allow_any_instance_of(protected_tool).to receive(:approval_display).and_return(display)
    end
    target = if stage == :proof
      allow(Phronomy::Agent::TerminalPersistenceEvidence).to receive(:detached_outcome)
    else
      allow_any_instance_of(Phronomy::Agent::ExecutionOutcomeCommitter).to receive(:serialize_approval_request)
    end
    target.and_wrap_original do |original, *args|
      Thread.current[:materialization_approval_conversion] = true
      original.call(*args)
    ensure
      Thread.current[:materialization_approval_conversion] = nil
    end
    @approval_trace = TracePoint.new(:call) do |trace|
      next unless Thread.current[:materialization_approval_conversion] &&
        trace.defined_class == Phronomy::Agent::ToolApprovalRequest

      if trace.method_id == :to_h
        counts[:approval_conversion] += 1
        raise IOError, "Public notification export is unavailable at this boundary"
      elsif stage == :encoding && trace.method_id == :persistence_payload
        counts[:approval_conversion] += 1
        raise IOError, "The approval persistence subject is unavailable"
      end
    end
    @approval_trace.enable
  end

  def await_retained_failure
    expect { result_of(@original) }.to raise_error(Phronomy::Agent::OutcomeRecoveryError) do |error|
      @failure, @recovery = error, error.recovery
    end
    @execution_id = @recovery.execution_id
    @prepared_counts = @counts.dup
    expect(@agent.pending_outcome_recovery(execution_id: @execution_id)).to equal(@recovery)
    expect { @agent.unload! }.to raise_error(Phronomy::AgentBusyError)
  end

  def saved_execution = stores.agent.executions.load(@execution_id)

  def assert_no_record_writes
    expect_any_instance_of(Phronomy::Persistence::ContentRepository).not_to receive(:put)
    expect_any_instance_of(Phronomy::Agent::Persistence::JournalRepository).not_to receive(:append)
    expect_any_instance_of(Phronomy::Agent::Persistence::ExecutionRepository).not_to receive(:save)
    expect_any_instance_of(Phronomy::Agent::Persistence::AgentRepository).not_to receive(:save)
  end

  def expect_captured_pre(receipt)
    expect(receipt.outcome).to eq(:confirmed_pre), receipt.error&.cause&.full_message
    expect(receipt.application_state).to eq(:pending)
    expect(receipt.ownership_state).to eq(:retained)
    expect(receipt.submission_state).to eq(:admitted)
    expect(saved_execution.status).to eq(:active)
    expect(@counts).to eq(@prepared_counts)
  end

  def expect_recovered(receipt, output: "captured report", unload: true)
    expect(receipt.outcome).to eq(:confirmed_post), receipt.error&.cause&.full_message
    expect(receipt.application_state).to eq(:applied)
    expect(receipt.ownership_state).to eq(:released)
    expect(receipt.execution.result).to eq(output)
    expect(receipt.execution).to eq(stores.agent.observe_execution(agent_id: @agent.agent_id, execution_id: @execution_id))
    expect(@counts).to eq(@prepared_counts)
    expect { result_of(@original) }.to raise_error { |error| expect(error).to equal(@failure) }
    transcript = @agent.transcript_messages
    expect(transcript.map(&:role)).to include(:user, :assistant, :tool)
    expect(transcript.last.content).to eq("captured answer") if output.is_a?(String)
    expect(@agent.unload!).to be(true) if unload
  end

  it "preserves the complete ordinary result and canonical transcript" do
    setup_report(fault: :none)
    start_report
    result = result_of(@original)
    expect(result.fetch(:output)).to equal(@output)
    expect(result.fetch(:messages).map(&:to_h)).to eq(@agent.transcript_messages.map(&:to_h))
    expect(result.fetch(:messages).map(&:role)).to include(:user, :assistant, :tool)
    expect(@counts).to include(provider: 2, tool: 1, output_conversion: 1)
    expect(@agent.unload!).to be(true)
  end

  def fail_report_text(child: false, &on_failure)
    setup_report(fault: :none, child: child)
    counts = @counts
    @output.define_singleton_method(:to_s) do
      counts[:output_conversion] += 1
      on_failure&.call
      raise IOError, "The external projector consumed its only input"
    end
    @prefix_ids = []
    allow_any_instance_of(Phronomy::Agent::ExecutionOutcomeCommitter).to receive(:encode_runtime_records).and_wrap_original do |original, *args, **options|
      original.call(*args, **options).tap do |records, _calls|
        @prefix_ids.concat(records.map(&:record_id)) if args[1].execution.agent_id == @agent.agent_id
      end
    end
    start_report
    await_retained_failure
    expect(@failure.cause).to be_a(IOError)
    expect(@failure.cause.message).to include("only input")
    expect(@recovery).to be_output_text_required
    expect(@prefix_ids).not_to be_empty
  end

  def supply_report_text(text, revision: @recovery.expected_execution_revision, agent: @agent)
    agent.supply_outcome_text(recovery: @recovery, expected_revision: revision, text: text)
  end

  it "uses independently known output text without repeating the partial encoding, Provider or Tool" do
    fail_report_text
    expect(@agent.reconcile_outcome(recovery: @recovery).outcome).to eq(:unavailable)
    expect(@agent.retry_outcome(recovery: @recovery).ownership_state).to eq(:retained)
    expect(@recovery.expected_execution_revision).to eq(saved_execution.execution_revision)
    reported_text = Class.new(String) do
      def encode(*) = raise("Extension text must not control encoding")
      def to_str = raise("Extension text must not control conversion")
      def initialize_copy(*) = raise("Extension text must not control copying")
    end
    text = reported_text.new("verified application text")
    expect(supply_report_text(text)).to be(true)
    text.replace("modified by the caller")
    expect(supply_report_text("verified application text")).to be(true)
    expect { supply_report_text("different text") }.to raise_error(ArgumentError)
    expect(@recovery).not_to be_output_text_required
    expect(saved_execution.status).to eq(:active)
    expect_captured_pre(@agent.reconcile_outcome(recovery: @recovery))
    receipt = @agent.retry_outcome(recovery: @recovery)
    expect(receipt.execution.result).to eq("verified application text")
    expect(receipt.ownership_state).to eq(:released)
    expect(saved_execution.metadata.fetch("outcome_text_source")).to eq("application")
    ids = stores.agent.journals.read(@agent.agent_id, after: 0, limit: 100).map(&:record_id)
    expect(ids & @prefix_ids).to match_array(@prefix_ids)
    expect(@counts).to eq(@prepared_counts)
    expect(@counts).to include(provider: 2, tool: 1, output_conversion: 1)
    expect { result_of(@original) }.to raise_error { |error| expect(error).to equal(@failure) }
    expect { supply_report_text("verified application text") }.to raise_error(Phronomy::Error)
  end

  it "retains a failed text projection while the backend identity is unavailable" do
    identity_unavailable = false
    allow(stores.agent).to receive(:execution_evidence_identity).and_wrap_original do |lookup|
      raise IOError, "Backend identity temporarily unavailable" if identity_unavailable
      lookup.call
    end
    fail_report_text { identity_unavailable = true }
    expect { stores.agent.execution_evidence_identity }.to raise_error(IOError, /identity temporarily unavailable/)
    expect(supply_report_text("known text")).to be(true)
    identity_unavailable = false
    receipt = @agent.retry_outcome(recovery: @recovery)
    expect(receipt.execution.result).to eq("known text")
    expect(receipt.ownership_state).to eq(:released)
    expect(@counts).to eq(@prepared_counts)
  end

  it "rejects a foreign Agent, wrong subject revision and invalid supplied data" do
    fail_report_text
    other = parent_class.create(**options)
    expect { supply_report_text("verified", agent: other) }.to raise_error(ArgumentError, /another Agent/)
    expect { supply_report_text("verified", revision: @recovery.expected_execution_revision + 1) }.to raise_error(ArgumentError, /revision/)
    expect { supply_report_text(Object.new) }.to raise_error(ArgumentError, /text/)
    expect { supply_report_text((+"\xFF").force_encoding(Encoding::UTF_8)) }.to raise_error(ArgumentError, /UTF-8/)
    expect(@recovery).to be_output_text_required
    expect(saved_execution.status).to eq(:active)
  end

  it "keeps a later text request on the same recovery after an earlier native read failed" do
    setup_report(fault: :none, child: true)
    conversions = 0
    @output.define_singleton_method(:to_s) do
      conversions += 1
      raise IOError, "Single-use text projection failed"
    end
    initial_fault = IOError.new("First child observation is unavailable")
    planned_parent = parent.agent_id
    first = true
    allow_any_instance_of(Phronomy::MultiAgent::DurableSubagentCoordinator).to receive(:read_change_facts)
      .and_wrap_original do |work, change, scope|
        if first && change.kind == :terminal && change.agent_id == planned_parent
          first = false
          raise initial_fault
        end
        work.call(change, scope)
      end
    start_report
    await_retained_failure
    expect(@failure.cause).to equal(initial_fault)
    expect(@recovery).not_to be_output_text_required
    expect(conversions).to eq(0)
    readback = @agent.reconcile_outcome(recovery: @recovery)
    expect(readback.outcome).to eq(:confirmed_pre)
    expect(readback.ownership_state).to eq(:retained)
    expect(conversions).to eq(0)
    expect(@recovery).not_to be_output_text_required
    second = @agent.retry_outcome(recovery: @recovery)
    expect(second.outcome).to eq(:unavailable)
    expect(second.error.cause.message).to eq("Single-use text projection failed")
    expect(@recovery).to be_output_text_required
    supply_report_text("verified report")
    receipt = @agent.retry_outcome(recovery: @recovery)
    expect(receipt.execution.result).to eq("verified report")
    expect(receipt.ownership_state).to eq(:released)
    expect(conversions).to eq(1)
    expect(@counts[:provider]).to eq(3)
    expect { result_of(@original) }.to raise_error { |error| expect(error).to equal(@failure) }
  end

  it "binds one text fact when two application callers supply competing values" do
    fail_report_text
    ready = Queue.new
    go = Queue.new
    outcomes = %w[first second].map do |value|
      Thread.new do
        ready << true
        go.pop
        begin
          [value, supply_report_text(value)]
        rescue ArgumentError
          [value, false]
        end
      end
    end
    2.times { take(ready) }
    2.times { go << true }
    results = outcomes.map(&:value).to_h
    expect(results.values).to contain_exactly(true, false)
    receipt = @agent.retry_outcome(recovery: @recovery)
    expect(receipt.execution.result).to eq(results.key(true))
    expect(@counts).to eq(@prepared_counts)
  end

  it "cannot overwrite an execution advanced after the final text projection failed" do
    fail_report_text
    initial = saved_execution
    stores.agent.executions.save(initial.execution_id, expected_revision: initial.execution_revision,
      execution: initial.with(metadata: initial.metadata.merge("external_revision" => true)))
    changed = saved_execution
    supply_report_text("externally verified")
    receipt = @agent.retry_outcome(recovery: @recovery)
    expect(receipt.outcome).to eq(:unresolved)
    expect(receipt.ownership_state).to eq(:retained)
    expect(saved_execution.to_h).to eq(changed.to_h)
    expect(@counts).to eq(@prepared_counts)
  end

  it "still requires the original child's durable hold before retrying supplied text" do
    fail_report_text(child: true)
    extension = stores.agent.execution_extension(agent_id: @agent.agent_id, execution_id: @execution_id,
      binding_key: Phronomy::MultiAgent::DurableSubagentCoordinator::BINDING_KEY)
    child = stores.multi_agent.contents.fetch_json(extension.state_ref).fetch("children").fetch(0)
    hold = stores.agent.retained_references(agent_id: child.fetch("agent_id")).find { |entry| entry.owner_key == "subagent:#{@execution_id}" }
    expect(hold).not_to be_nil
    stores.agent.coordinator.atomic do |scope|
      stores.agent.release_retention(agent_id: child.fetch("agent_id"), owner_key: hold.owner_key, scope: scope)
    end
    supply_report_text("externally verified")
    denied = @agent.retry_outcome(recovery: @recovery)
    expect(denied.ownership_state).to eq(:retained)
    expect(saved_execution.status).to eq(:active)
    stores.agent.retain(hold)
    recovered = @agent.retry_outcome(recovery: @recovery)
    expect(recovered.execution.result).to eq("externally verified")
    expect(recovered.ownership_state).to eq(:released)
    expect(@counts).to eq(@prepared_counts)
    expect(@counts).to include(provider: 3, output_conversion: 1)
  end

  it "finishes read-only hydration without replaying the encoded report or writing records" do
    setup_report
    start_report
    await_retained_failure
    assert_no_record_writes
    expect_captured_pre(@agent.reconcile_outcome(recovery: @recovery))
    expect(@counts).to include(provider: 2, tool: 1, output_conversion: 1)
    expect { result_of(@original) }.to raise_error { |error| expect(error).to equal(@failure) }
  end

  it "retries captured writes explicitly and settles a new exact observer with the durable result" do
    setup_report
    start_report
    await_retained_failure
    later = @agent.resume_async(@execution_id)
    eventually { @agent.__execution_environment.registry.agent_completion_waiters(@execution_id).any? }
    expect(later.done?).to be(false)
    expect_captured_pre(@agent.reconcile_outcome(recovery: @recovery))
    receipt = @agent.retry_outcome(recovery: @recovery)
    observation = result_of(later)
    expect(observation).to include(status: :completed, result: "captured report", output: "captured report")
    expect(observation).not_to have_key(:messages)
    expect_recovered(receipt)
  end

  it "preserves structured output and validates it only once across materialization recovery" do
    setup_report(structured: true)
    schema = {type: "object", properties: {answer: {type: "string"}}, required: ["answer"], additionalProperties: false}
    start_report(output_schema: schema)
    await_retained_failure
    expect(@counts[:validation]).to eq(1)
    expect_captured_pre(@agent.reconcile_outcome(recovery: @recovery))
    receipt = @agent.retry_outcome(recovery: @recovery)
    expect(receipt.execution.raw_output).to eq('{"answer":"captured report"}')
    expect_recovered(receipt, output: {"answer" => "captured report"})
  end

  it "publishes the captured bytes when the original output changes before hydration recovers" do
    setup_report
    text = +"captured report"
    @agent.add_output_filter(->(_output) { text })
    start_report
    await_retained_failure
    text.replace("changed after encoding")
    expect_captured_pre(@agent.reconcile_outcome(recovery: @recovery))
    expect_recovered(@agent.retry_outcome(recovery: @recovery))
    expect(text).to eq("changed after encoding")
    expect(text).not_to be_frozen
  end

  it "keeps successful hydration when later proof construction fails" do
    setup_report
    start_report
    await_retained_failure
    armed = true
    allow(Phronomy::Agent::TerminalPersistenceEvidence).to receive(:capture_values).and_wrap_original do |original, *args, **options|
      if armed
        armed = false
        raise IOError, "Read-only persistence proof construction is unavailable"
      end
      original.call(*args, **options)
    end
    failed = @agent.reconcile_outcome(recovery: @recovery)
    expect(failed.outcome).to eq(:unavailable)
    expect(failed.ownership_state).to eq(:retained)
    materializations = @materialization_count
    reads = @read_count
    expect_captured_pre(@agent.reconcile_outcome(recovery: @recovery))
    expect(@materialization_count).to eq(materializations)
    expect(@read_count).to eq(reads)
    receipt = @agent.retry_outcome(recovery: @recovery)
    expect(@materialization_count).to eq(materializations)
    expect(@read_count).to eq(reads)
    expect_recovered(receipt)
  end

  it "preserves ordinary output identity and full messages without copying its application subclass" do
    setup_report(fault: :none)
    text = install_uncopyable_output
    start_report
    result = result_of(@original)
    expect(result.fetch(:output)).to equal(text)
    expect(result.fetch(:messages).map(&:to_h)).to eq(@agent.transcript_messages.map(&:to_h))
    expect(result.fetch(:messages).map(&:role)).to include(:user, :assistant, :tool)
    expect(@counts).to include(provider: 2, tool: 1)
    expect(@counts[:custom_copy]).to eq(0)
    execution = stores.agent.observe_execution(agent_id: @agent.agent_id, execution_id: result.fetch(:execution_id))
    expect(execution.status).to eq(:completed)
    expect(execution.result).to eq("captured report")
    expect(@agent.unload!).to be(true)
  end

  it "recovers encoded facts without copying a changed application output or replacing its semantic result" do
    setup_report
    text = install_uncopyable_output
    start_report
    await_retained_failure
    expect(@failure.cause).to be_a(IOError)
    expect(@failure.cause.message).to eq("Immutable report transcript content is unavailable")
    text.replace("changed after encoding")
    later = @agent.resume_async(@execution_id)
    eventually { @agent.__execution_environment.registry.agent_completion_waiters(@execution_id).any? }
    expect_captured_pre(@agent.reconcile_outcome(recovery: @recovery))
    expect(@counts[:custom_copy]).to eq(0)
    receipt = @agent.retry_outcome(recovery: @recovery)
    observation = result_of(later)
    expect(observation).to include(status: :completed, result: "captured report", output: "captured report")
    expect(observation).not_to have_key(:messages)
    expect_recovered(receipt)
    expect(text).to eq("changed after encoding")
    expect(text).not_to be_frozen
    expect(@counts[:custom_copy]).to eq(0)
  end

  it "does not reenter a genuinely failed complete-input constructor" do
    setup_report
    start_report
    await_retained_failure
    failure = IOError.new("Complete input could not be constructed")
    attempts = 0
    allow(Phronomy::Agent::TerminalPersistenceEvidence::CapturedInput).to receive(:new).and_wrap_original do |original, *args, **options|
      attempts += 1
      raise failure if attempts == 1

      original.call(*args, **options)
    end
    assert_no_record_writes
    first = @agent.reconcile_outcome(recovery: @recovery)
    expect(first.outcome).to eq(:unavailable)
    expect(first.error.cause).to equal(failure)
    reads = @read_count
    2.times do
      receipt = @agent.retry_outcome(recovery: @recovery)
      expect(receipt.outcome).to eq(:unavailable)
      expect(receipt.ownership_state).to eq(:retained)
      expect(receipt.error.cause).to equal(first.error.cause)
    end
    expect(attempts).to eq(1)
    expect(@counts).to eq(@prepared_counts)
    expect(@read_count).to eq(reads)
    expect(saved_execution.status).to eq(:active)
  end

  %i[persistent missing corrupt].each do |fault|
    it "retains custody while the captured transcript read remains #{fault}" do
      setup_report(fault: fault)
      start_report
      await_retained_failure
      expected_error = {persistent: IOError, missing: Phronomy::Persistence::NotFoundError, corrupt: Phronomy::ContentStore::IntegrityError}.fetch(fault)
      expect(@failure.cause).to be_a(expected_error)
      assert_no_record_writes
      2.times do
        receipt = @agent.retry_outcome(recovery: @recovery)
        expect(receipt.outcome).to eq(:unavailable)
        expect(receipt.error.cause).to be_a(expected_error)
        expect(receipt.application_state).to eq(:pending)
        expect(receipt.ownership_state).to eq(:retained)
      end
      expect(saved_execution.status).to eq(:active)
      expect(@counts).to eq(@prepared_counts)
    end
  end

  it "coalesces hydration observers and keeps an active read when one observer cancels" do
    setup_report
    start_report
    await_retained_failure
    @recovery_gate = gate
    first = @agent.reconcile_outcome_async(recovery: @recovery)
    take(@recovery_gate.fetch(:entered))
    second = @agent.reconcile_outcome_async(recovery: @recovery)
    first.cancel!
    blocked = result_of(@agent.retry_outcome_async(recovery: @recovery))
    expect(blocked.outcome).to eq(:unavailable)
    expect(blocked.ownership_state).to eq(:retained)
    expect(@read_count).to eq(2)
    expect(@counts).to eq(@prepared_counts)
    @recovery_gate.fetch(:release) << true
    expect_captured_pre(result_of(second))
    expect { result_of(first) }.to raise_error(Phronomy::CancellationError)
    reads = @read_count
    expect_recovered(@agent.retry_outcome(recovery: @recovery))
    expect(@read_count).to be >= reads
  end

  it "does not reuse a retained checkpoint with another Store identity" do
    setup_report
    start_report
    await_retained_failure
    allow(stores.agent).to receive(:execution_evidence_identity).and_return(Object.new)
    blocked = @agent.retry_outcome(recovery: @recovery)
    expect(blocked.outcome).to eq(:unavailable)
    expect(blocked.ownership_state).to eq(:retained)
    expect(saved_execution.status).to eq(:active)
    expect(@counts).to eq(@prepared_counts)
    allow(stores.agent).to receive(:execution_evidence_identity).and_call_original
    expect_recovered(@agent.retry_outcome(recovery: @recovery))
  end

  it "does not overwrite a changed durable execution after hydration" do
    setup_report
    start_report
    await_retained_failure
    current = saved_execution
    stores.agent.executions.save(@execution_id, expected_revision: current.execution_revision,
      execution: current.with(metadata: current.metadata.merge("other_owner" => true)))
    changed = saved_execution.to_h
    assert_no_record_writes
    receipt = @agent.retry_outcome(recovery: @recovery)
    expect(receipt.outcome).to eq(:unresolved)
    expect(receipt.ownership_state).to eq(:retained)
    expect(saved_execution.to_h).to eq(changed)
    expect(@counts).to eq(@prepared_counts)
  end

  it "retains the exact plan when cancellation changes its guarded facts" do
    setup_report
    start_report
    await_retained_failure
    result_of(@agent.cancel_async(@execution_id))
    expect(stores.agent.cancellation_requested?(agent_id: @agent.agent_id, execution_id: @execution_id)).to be(true)
    assert_no_record_writes
    receipt = @agent.retry_outcome(recovery: @recovery)
    expect(receipt.outcome).to eq(:unresolved)
    expect(receipt.ownership_state).to eq(:retained)
    expect(saved_execution.status).to eq(:active)
    expect(@counts).to eq(@prepared_counts)
  end

  it "waits for the original physical reader after its logical timeout" do
    setup_report
    @initial_gate = gate
    pool = @runtime.offload
    allow_any_instance_of(Phronomy::Agent::OutcomeRecoveryOperation).to receive(:start).and_wrap_original do |original|
      allow(pool).to receive(:submit).and_wrap_original do |submit, **options, &work|
        submit.call(**options.merge(timeout: 0.02), &work)
      end
      original.call
    end
    start_report
    take(@initial_gate.fetch(:entered))
    eventually { pool.abandoned_active_count == 1 }
    await_retained_failure
    blocked = @agent.retry_outcome(recovery: @recovery)
    expect(blocked.outcome).to eq(:unavailable)
    expect(blocked.ownership_state).to eq(:retained)
    expect(@read_count).to eq(1)
    expect(@counts).to eq(@prepared_counts)
    allow(pool).to receive(:submit).and_call_original
    @initial_gate.fetch(:release) << true
    eventually { pool.abandoned_active_count.zero? }
    expect_captured_pre(@agent.reconcile_outcome(recovery: @recovery))
    expect_recovered(@agent.retry_outcome(recovery: @recovery))
  end

  it "checks current child custody before replaying a hydrated parent outcome" do
    setup_report(child: true)
    start_report
    await_retained_failure
    extension = stores.agent.execution_extension(agent_id: @agent.agent_id, execution_id: @execution_id,
      binding_key: Phronomy::MultiAgent::DurableSubagentCoordinator::BINDING_KEY)
    child = stores.multi_agent.contents.fetch_json(extension.state_ref).fetch("children").fetch(0)
    hold = stores.agent.retained_references(agent_id: child.fetch("agent_id")).find do |value|
      value.owner_key == "subagent:#{@execution_id}"
    end
    expect(hold).not_to be_nil
    stores.agent.coordinator.atomic do |scope|
      stores.agent.release_retention(agent_id: child.fetch("agent_id"), owner_key: hold.owner_key, scope: scope)
    end
    expect_captured_pre(@agent.reconcile_outcome(recovery: @recovery))
    blocked = @agent.retry_outcome(recovery: @recovery)
    expect(blocked.outcome).to eq(:confirmed_pre)
    expect(blocked.ownership_state).to eq(:retained)
    expect(blocked.error.cause).to be_a(Phronomy::Persistence::StateConflictError)
    expect(@counts).to eq(@prepared_counts)
    stores.agent.retain(hold)
    receipt = @agent.retry_outcome(recovery: @recovery)
    expect(receipt.outcome).to eq(:confirmed_post), receipt.error&.cause&.full_message
    expect(receipt.execution.result).to eq("captured report")
    expect(@counts).to eq(@prepared_counts)
    expect(@counts[:provider]).to eq(3)
    expect { result_of(@original) }.to raise_error { |error| expect(error).to equal(@failure) }
    expect(@agent.unload_with_completed_child!(@execution_id, execution_id: child.fetch("execution_id"))).to be(true)
  end

  it "keeps a valid approval wait without exporting the public notification for a private proof" do
    setup_approval_conversion_failure(stage: :proof)
    start_report
    @original.on_complete { |_value, error| events << error if error }
    request = take(events)
    expect(request).to be_a(Phronomy::Agent::ToolApprovalRequest)
    @execution_id = request.execution_id
    expect(saved_execution.status).to eq(:suspended)
    expect(saved_execution.approval_request).to eq(Phronomy::Agent::RuntimeRecordEncoder.json_value(request.to_h))
    expect(@agent.pending_outcome_recovery(execution_id: @execution_id)).to be_nil
    expect(@counts[:approval_conversion]).to eq(0)
    expect(@counts[:provider]).to eq(1)
    expect(@original.done?).to be(false)
    rejected = @agent.approve_async(@execution_id, approval_request_id: request.id, approved: false)
    expect(result_of(rejected).fetch(:rejected)).to be(true)
    expect(result_of(@original).fetch(:rejected)).to be(true)
    expect(@counts[:approval_conversion]).to eq(0)
    expect(@counts[:provider]).to eq(1)
    expect(@agent.unload!).to be(true)
  end

  it "publishes a native approval wait even if public notification export would fail during persistence" do
    setup_approval_conversion_failure(stage: :public_export)
    start_report
    @original.on_complete { |_value, error| events << error if error }
    request = take(events)
    expect(request).to be_a(Phronomy::Agent::ToolApprovalRequest)
    @execution_id = request.execution_id
    record = saved_execution.working_records.find { |entry| entry.kind == :approval_required }
    expect(stores.agent.contents.fetch_json(record.content_ref)).to eq(saved_execution.approval_request)
    expect(saved_execution.status).to eq(:suspended)
    expect(saved_execution.approval_request).to include("id" => request.id, "execution_id" => request.execution_id)
    expect(saved_execution.approval_request.fetch("items").fetch(0)).to include(
      "tool_invocation_id" => request.items.fetch(0).tool_invocation_id, "tool_call_id" => "approval-call"
    )
    expect(@counts).to include(provider: 1)
    expect(@counts[:approval_conversion]).to eq(0)
    expect(@original.done?).to be(false)
    expect(result_of(@agent.approve_async(@execution_id, approval_request_id: request.id, approved: false))).to include(rejected: true)
    expect(result_of(@original)).to include(rejected: true)
    expect(@counts).to include(provider: 1)
    expect(@counts[:approval_conversion]).to eq(0)
    expect(@agent.unload!).to be(true)
  end

  [true, false].each do |native|
    it "finishes a known-invalid approval display without publishing it (native: #{native})" do
      setup_approval_conversion_failure(stage: :display, native: native, display: {
        arguments: {}, facts: {destinations: [{:region => "east", "region" => "west"}]}
      })
      start_report
      expect { result_of(@original) }.to raise_error(Phronomy::ConfigurationError) do |error|
        expect(error.code).to eq("agent.approval_display_duplicate_key")
      end
      @execution_id = stores.agent.executions.list(@agent.agent_id).first.execution_id
      expect(saved_execution.status).to eq(:failed)
      expect(saved_execution.approval_request).to be_nil
      expect(stores.agent.contents.fetch_json(saved_execution.error_ref).fetch("code"))
        .to eq("agent.approval_display_duplicate_key")
      expect(events).to be_empty
      expect(@agent.pending_outcome_recovery(execution_id: @execution_id)).to be_nil
      expect(@counts[:provider]).to eq(1)
      expect(@agent.unload!).to be(true)
    end
  end

  [true, false].each do |native|
    it "finishes an approval when its worker projection proves conflicting names (native: #{native})" do
      projection = Object.new
      counts = @counts
      projection.define_singleton_method(:to_h) do
        counts[:display_projection] += 1
        {:region => "east", "region" => "west"}
      end
      setup_approval_conversion_failure(stage: :display, native: native, display: {
        arguments: {}, facts: {destinations: [projection]}
      })
      start_report
      expect { result_of(@original) }.to raise_error(Phronomy::ConfigurationError) do |error|
        expect(error.code).to eq("agent.approval_display_duplicate_key")
      end
      @execution_id = stores.agent.executions.list(@agent.agent_id).first.execution_id
      expect(saved_execution.status).to eq(:failed)
      expect(saved_execution.approval_request).to be_nil
      expect(stores.agent.contents.fetch_json(saved_execution.error_ref).fetch("code"))
        .to eq("agent.approval_display_duplicate_key")
      expect(events).to be_empty
      expect(@counts).to include(provider: 1, display_projection: 1)
      expect(@agent.pending_outcome_recovery(execution_id: @execution_id)).to be_nil
      expect(@agent.unload!).to be(true)
    end
  end

  it "does not project the native approval until the original guards can be read" do
    projection = Object.new
    counts = @counts
    projection.define_singleton_method(:to_h) do
      counts[:display_projection] += 1
      {:region => "east", "region" => "west"}
    end
    setup_approval_conversion_failure(stage: :display, display: {
      arguments: {}, facts: {destinations: [projection]}
    })
    first = true
    allow_any_instance_of(Phronomy::MultiAgent::DurableSubagentCoordinator).to receive(:read_terminal_facts).and_wrap_original do |read, *args, **options|
      if first
        first = false
        raise IOError, "first native read unavailable"
      end
      read.call(*args, **options)
    end

    start_report
    await_retained_failure
    expect(@counts[:display_projection]).to eq(0)
    expect(@agent.reconcile_outcome(recovery: @recovery).outcome).to eq(:confirmed_pre)
    expect(@counts[:display_projection]).to eq(0)
    receipt = @agent.retry_outcome(recovery: @recovery)
    expect(receipt.outcome).to eq(:confirmed_post)
    expect(receipt.ownership_state).to eq(:released)
    expect(saved_execution.status).to eq(:failed)
    expect(stores.agent.contents.fetch_json(saved_execution.error_ref).fetch("code"))
      .to eq("agent.approval_display_duplicate_key")
    expect(events).to be_empty
    expect(@counts).to include(provider: 1, display_projection: 1)
  end

  it "does not project approval when native cancellation is already waiting for a child" do
    coordinator = Phronomy::MultiAgent::DurableSubagentCoordinator.new(agent_class: parent.class, persistence: stores)
    subject = Phronomy::Agent::OutcomePlanning::Subject.new(agent_id: "parent", execution_id: "parent-execution",
      extension: nil, cancel_requested: true, recovery_required: false, finishing: false)
    child = Phronomy::Agent::ExecutionObservation.from_result(
      agent_id: "child", execution_id: "child-execution", status: :active
    )
    snapshot = {"children" => [{"agent_id" => child.agent_id, "execution_id" => child.execution_id}]}
    facts = [snapshot, true, {[child.agent_id, child.execution_id] => child}]
    _, pending, data = coordinator.__send__(:terminal_outcome_plan, subject, nil, facts, []) do
      raise "An approval cannot be projected while cancellation waits for a child"
    end
    expect(pending).to be(true)
    expect(data).to eq(snapshot.merge("cancel_requested" => true))
  end

  it "retains custody when the original approval request cannot be encoded" do
    setup_approval_conversion_failure(stage: :encoding)
    start_report
    await_retained_failure
    expect(@recovery).not_to be_output_text_required
    expect { supply_report_text("unrelated final text") }.to raise_error(Phronomy::Error)
    expect(@failure.cause).to be_a(IOError)
    expect(@counts).to include(provider: 1, approval_conversion: 1)
    assert_no_record_writes
    %i[reconcile_outcome retry_outcome retry_outcome_submission].each do |method|
      receipt = @agent.public_send(method, recovery: @recovery)
      expect(receipt.outcome).to eq(:unavailable)
      expect(receipt.ownership_state).to eq(:retained)
      expect(receipt.submission_state).to eq(:admitted)
    end
    expect(@counts).to eq(@prepared_counts)
    expect(saved_execution.status).to eq(:active)
  end
end
