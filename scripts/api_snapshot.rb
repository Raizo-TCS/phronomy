#!/usr/bin/env ruby
# frozen_string_literal: true

# scripts/api_snapshot.rb
#
# Dumps the public instance methods of all Stable/Beta product API classes to
# JSON. Testing helpers are intentionally excluded from this compatibility gate.
# The snapshot is stored in spec/fixtures/api_snapshot.json and is used by
# spec/phronomy/api_compatibility_spec.rb to detect unintended API removals.
#
# Usage:
#   ruby scripts/api_snapshot.rb --write
#   ruby scripts/api_snapshot.rb

require "json"
require "fileutils"
require_relative "../lib/phronomy"

PUBLIC_API_ENTRIES = [
  # Stable
  Phronomy::Error,
  Phronomy::AgentNotFoundError,
  Phronomy::AgentUnloadedError,
  Phronomy::Agent,
  Phronomy::Agent::Scope,
  Phronomy::Agent::OutputError,
  Phronomy::Agent::ScopeCleanupError,
  # Public management contracts
  Phronomy::Runtime,
  Phronomy::Runtime::ShutdownManagementResult,
  Phronomy::StoppedTerminalCustody,
  Phronomy::StoppedTerminalCustody::Receipt,
  Phronomy::MultiAgent::TeamNotFoundError,
  Phronomy::MultiAgent::TeamBusyError,
  Phronomy::MultiAgent::TeamCancellationDeliveryError,
  Phronomy::Embeddings::AuthenticationError,
  Phronomy::Embeddings::RateLimitError,
  Phronomy::Agent::Base,
  Phronomy::Agent::HostedInvocation,
  Phronomy::Agent::ApprovalWait,
  Phronomy::Agent::ReservedExecution,
  Phronomy::Agent::ExecutionObservation,
  Phronomy::Agent::TerminalRecovery,
  Phronomy::Agent::TerminalRecoveryError,
  Phronomy::Agent::TerminalRecoveryResult,
  Phronomy::Agent::OutcomeRecovery,
  Phronomy::Agent::OutcomeRecoveryError,
  Phronomy::Agent::OutcomeRecoveryResult,
  Phronomy::Agent::ApprovalRecovery,
  Phronomy::Agent::ApprovalRecoveryError,
  Phronomy::Agent::ApprovalRecoveryResult,
  Phronomy::Agent::DispatchRecovery,
  Phronomy::Agent::DispatchRecoveryError,
  Phronomy::Agent::DispatchRecoveryResult,
  Phronomy::Agent::InitialPreparationRecovery,
  Phronomy::Agent::InitialPreparationRecoveryError,
  Phronomy::Agent::InitialPreparationRecoveryResult,
  Phronomy::Agent::KnowledgeItem,
  Phronomy::Agent::Retention,
  Phronomy::Agent::ExecutionExtensionState,
  Phronomy::Agent::ControlRequest,
  Phronomy::Context::ContextPolicy,
  Phronomy::Context::ContextPolicyInput,
  Phronomy::Context::ContextPolicyInput::Provenance,
  Phronomy::Context::ContextPolicyInput::InstructionItem,
  Phronomy::Context::ContextPolicyInput::KnowledgeItem,
  Phronomy::Context::ContextPolicyInput::ToolItem,
  Phronomy::Context::ContextPolicyInput::ConversationItem,
  Phronomy::Context::ContextPlan,
  Phronomy::InvocationContext,
  Phronomy::Tool::Base,
  Phronomy::Workflow,
  Phronomy::Workflow::Builder,
  Phronomy::WorkflowTaskResumeError,
  Phronomy::WorkflowTerminalRecovery,
  Phronomy::WorkflowTerminalRecoveryError,
  Phronomy::WorkflowTerminalRecoveryResult,
  Phronomy::WorkflowContext,
  Phronomy::Invocation,
  Phronomy::AsyncResult,
  Phronomy::Execution::Outcome,
  Phronomy::ExecutionIncompleteError,
  Phronomy::Context::PromptTemplate,
  # Beta
  Phronomy::Agent::ExecutionRejectedError,
  Phronomy::Agent::ExecutionChange,
  Phronomy::MultiAgent::Store,
  Phronomy::PersistenceComposition,
  Phronomy::Tool::Schema,
  Phronomy::Tool::CallRequest,
  Phronomy::Tool::Operation,
  Phronomy::LLMAdapter::Base,
  Phronomy::LLMAdapter::Request,
  Phronomy::LLMAdapter::StructuredOutputUnsupportedError,
  Phronomy::OutputParser::JsonSchemaParser,
  Phronomy::LLMAdapter::Message,
  Phronomy::LLMAdapter::Response,
  Phronomy::LLMAdapter::StreamChunk,
  Phronomy::LLMAdapter::TokenUsage,
  Phronomy::MultiAgent::Handoff,
  Phronomy::MultiAgent::HandoffPolicy,
  Phronomy::MultiAgent::HandoffRunner,
  Phronomy::MultiAgent::HandoffFinalizationError,
  Phronomy::MultiAgent::Orchestrator,
  Phronomy::MultiAgent::Orchestrator::ChildCleanupError,
  Phronomy::MultiAgent::TeamCoordinator,
  Phronomy::Filter::Base,
  Phronomy::Filter::PromptInjectionFilter,
  Phronomy::Storage::AsyncClient,
  Phronomy::VectorStore::Base,
  Phronomy::VectorStore::AsyncClient,
  Phronomy::VectorStore::InMemory,
  Phronomy::Embeddings::Base,
  Phronomy::Embeddings::AsyncClient,
  Phronomy::Tracing::Base,
  Phronomy::Tracing::NullTracer,
  Phronomy::Tools::Mcp,
  Phronomy::Tools::Mcp::CleanupHandle,
  Phronomy::Tools::Mcp::CleanupTransfer,
  Phronomy::Tools::Mcp::CleanupError,
  Phronomy::Tools::Agent,
  Phronomy::Tools::VectorSearch
].freeze

BASELINE_INSTANCE_METHODS = (
  Object.public_instance_methods |
  Kernel.public_instance_methods
).uniq.freeze

BASELINE_CLASS_METHODS = (
  Class.public_methods |
  Module.public_methods
).uniq.freeze

def snapshot_entry(klass)
  if klass.instance_of?(Module)
    own_methods = klass.public_instance_methods(false).sort
    {
      "name" => klass.name,
      "type" => "module",
      "public_instance_methods" => own_methods,
      "public_class_methods" => (klass.public_methods(false) - BASELINE_CLASS_METHODS).sort
    }
  else
    internal_methods = case klass.name
    when "Phronomy::InvocationContext" then %i[__bind_execution __execution_scope]
    when "Phronomy::Tool::Schema" then %i[for_tool_instance]
    when "Phronomy::Agent::ExecutionChange" then %i[captured_evidence perform]
    when "Phronomy::Tools::Mcp::CleanupHandle" then %i[acquire attach check_admission! close_entry]
    when "Phronomy::Tools::Mcp::CleanupTransfer" then %i[receiver?]
    else []
    end
    instance_methods = (klass.public_instance_methods - BASELINE_INSTANCE_METHODS - internal_methods).sort
    # Runtime exposes framework-facing Ruby methods; snapshot only its documented management boundary.
    instance_methods &= %i[reconcile_shutdown shutdown] if klass == Phronomy::Runtime
    instance_methods &= %i[forget_subagents] if klass == Phronomy::MultiAgent::Store
    instance_methods &= %i[context observe] if klass == Phronomy::Invocation
    instance_methods &= %i[name parent status done? alive? wait_result on_complete map flat_map] if klass == Phronomy::AsyncResult
    instance_methods &= %i[index status value error] if klass == Phronomy::Execution::Outcome
    # Data supplies VM-dependent helpers; the receipt contract is its own named fields.
    instance_methods &= klass.public_instance_methods(false) if klass == Phronomy::StoppedTerminalCustody::Receipt
    # Ruby visibility does not promote a documented framework helper to API.
    internal_class_methods = case klass.name
    when "Phronomy::MultiAgent::Orchestrator" then %i[__subagent_tool_name]
    when "Phronomy::Agent::ExecutionChange" then %i[read_agent_evidence]
    when "Phronomy::MultiAgent::Store" then %i[configured install_configured_provider]
    else []
    end
    class_methods = (klass.public_methods(false) - BASELINE_CLASS_METHODS - internal_class_methods).sort
    class_methods &= %i[instance reset_default!] if klass == Phronomy::Runtime
    class_methods &= %i[completed failed all_settled] if klass == Phronomy::AsyncResult
    class_methods = [] if klass == Phronomy::Execution::Outcome
    {
      "name" => klass.name,
      "type" => "class",
      "public_instance_methods" => instance_methods,
      "public_class_methods" => class_methods
    }
  end
end

snapshot = PUBLIC_API_ENTRIES.map { |entry| snapshot_entry(entry) }

if ARGV.include?("--write")
  path = File.expand_path("../spec/fixtures/api_snapshot.json", __dir__)
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, JSON.pretty_generate(snapshot) + "\n")
  puts "Wrote #{path}"
else
  puts JSON.pretty_generate(snapshot)
end
