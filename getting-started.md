# Getting started

This guide contains the setup and introductory examples that were previously
embedded in the repository README. The README remains the project entry point;
this document carries the longer operational examples.

Blocks marked `ruby runnable` are complete after `require "phronomy"` and provider
configuration. Other blocks are setup or partial examples that reuse definitions
from the surrounding section. See [application recipes](application-recipes.md)
for independent examples and explicit failure handling.

## Install

Add Phronomy to your Gemfile:

```ruby
gem "phronomy"
```

Then run:

```bash
bundle install
```

Phronomy uses RubyLLM for Large Language Model (LLM) access. Configure provider credentials and the
transport retry/timeout policy on RubyLLM itself:

```ruby
RubyLLM.configure do |c|
  c.openai_api_key = ENV["OPENAI_API_KEY"]
  # c.anthropic_api_key = ENV["ANTHROPIC_API_KEY"]

  c.request_timeout = 120
  c.max_retries = 3
  c.retry_interval = 0.1
  c.retry_backoff_factor = 2
  c.retry_interval_randomness = 0.5
end
```

Phronomy does not add a second LLM transport timeout/retry layer on top of the
configured adapter.

## Optional dependencies

Install only the backend gems required by your application:

| Gem | Required for |
|---|---|
| `pgvector` | `Phronomy::VectorStore::Pgvector` |
| `redis` | `Phronomy::VectorStore::RedisSearch` |
| `opentelemetry-api` | `Phronomy::Tracing::OpenTelemetryTracer` |

## Define a Tool and Agent

Use `Phronomy::Tool::Base` as the application-facing authoring API.

```ruby runnable
class WebSearch < Phronomy::Tool::Base
  description "Search the web"
  param :query, type: :string, desc: "Search query"

  def execute(query:)
    "Mock search result for: #{query}"
  end
end

class ResearchAgent < Phronomy::Agent::Base
  agent_definition id: "research-agent", version: 1
  model "gpt-4o"
  instructions "You are a research assistant. Use tools to answer questions."
  tools(WebSearch => nil)
  max_iterations 5
end

result = ResearchAgent.new.invoke("Research Ruby AI frameworks")
puts result[:output]
```

Every concrete stateful Agent definition declares a stable definition ID and
version. The definition identity is checked when persisted Agent state is loaded.

## Stateful Agent persistence

Phronomy Agents own their conversation history and persistent Knowledge. The
application does not need to pass the previous `messages` array back into every
invocation.

```ruby
persistence = Phronomy::PersistenceComposition.agent

agent = ResearchAgent.create(
  agent_id: "research-session-42",
  knowledge: ["Customer tier: enterprise"],
  persistence: persistence
)

agent.invoke("My name is Alice.")
agent.add_knowledge("Customer locale: ja-JP")
result = agent.invoke("What is my name?")

puts result[:output]
```

Resolve the same logical Agent when the same Persistence backend is available:

```ruby
agent = ResearchAgent.load(
  "research-session-42",
  persistence: persistence
)

agent.invoke("Continue our previous discussion.")
```

A Runtime has at most one mutable live Agent object for an `agent_id`. If the
Agent is already live, repeated `load` returns that exact Ruby object and does
not reload Persistence. If it is not live, `load` hydrates the durable Agent
once. Loading an ID that does not exist durably raises
`Phronomy::Persistence::NotFoundError`.

Use `get` when only a process-local lookup is wanted:

```ruby
live = ResearchAgent.get("research-session-42")
```

`get` never reads Persistence and returns `nil` when this Runtime has no live
owner. `new` and `create` are creation operations, not get-or-load operations;
they raise `AgentAlreadyExistsError` if the requested identity already exists.

While the Agent is live, it owns its current AgentRoot/Journal view and
Runtime/EventLoop owns process-local identity/admission/execution authority.
Phronomy persists snapshots at defined durability boundaries but does not reload
mutable Agent/Execution/Journal state before every LLM or Tool step. A conflicting
external durable write is surfaced as `Phronomy::Persistence::StateConflictError` rather than
silently merged into the live instance.

Read persisted conversation values without interpreting Journal storage:

```ruby
messages = agent.transcript_messages
messages.each { |message| puts "#{message.role}: #{message.content}" }
```

`transcript_messages_async` returns an AsyncResult with the same frozen array of
`LLMAdapter::Message` values. For the same durable root, these match
`result[:messages]`, including Tool calls, Tool results, non-text content and
opaque metadata. The operation selects root/generation and Journal records in one
transaction, then restores immutable content off EventLoop. It holds Agent
ownership until physical completion, including after logical cancellation.
The synchronous method refuses to wait on EventLoop. Content and integrity
failures propagate; an unreadable transcript is not an empty conversation.

`agent.transcript` remains a JournalRecord view. Knowledge is excluded from the
conversation. The application still owns authorization, role filtering and
presentation; reading invokes no LLM or Tool and changes no durable state.

The active transcript and Knowledge views can be advanced independently without
deleting the append-only canonical Journal:

```ruby
agent.clear_transcript!
agent.clear_knowledge!
agent.reset_context!
```

`purge!` is different: it explicitly destroys the logical Agent and removes its
persisted execution history from the configured Persistence backend. After a
successful purge the old Ruby object is permanently unusable; the textual
`agent_id` may then be used to create a new logical Agent.

## Sync and async Agent APIs

Use synchronous APIs at an external/top-level application boundary and async
APIs when the caller must remain non-blocking.

```ruby
result = agent.invoke("Hello")

task = agent.invoke_async("Hello")
result = task.wait_result
```

Public Agent events belong to the live Agent Runtime incarnation. Register
the listener when the Agent is materialized, not on each invocation:

```ruby
agent = ResearchAgent.load(
  "another-session-not-live-in-this-runtime",
  persistence: persistence,
  on_event: ->(event) {
    puts event.payload[:output] if event.type == :done
  }
)

task = agent.invoke_async("Hello")
```

This load assumes that the other Agent exists in Persistence but has not been
materialized in this Runtime. To listen to `research-session-42`, register its
listener in the original `create` call.

`new`, `create`, and `load` also accept an equivalent listener block.
Supplying both `on_event:` and a construction block is an error. If `load`
resolves an already-live same-process Agent, supplying any new listener/block
is also an error; the existing binding is immutable for that Runtime incarnation.

`Phronomy::AsyncResult` is the common caller-facing completion handle for asynchronous
Phronomy work. Logical lifecycle progress is driven by EventLoop/FSMSession;
synchronous work that must execute away from EventLoop is submitted to
OffloadPool. Both paths expose completion as an `AsyncResult`.

`AsyncResult#wait_result` is for an external caller. Do not block EventLoop waiting for
an AsyncResult that can only complete through that same EventLoop.

Streaming uses the same Agent-incarnation listener:

```ruby
agent = ResearchAgent.new(
  on_event: ->(event) {
    puts event.payload if event.type == :token
  }
)

agent.stream("Explain the design")
task = agent.stream_async("Explain another design")
```

`stream` / `stream_async` require an Agent event listener because event
delivery is their public streaming channel. Agent event callbacks execute on
EventLoop and therefore should return quickly.

## Human-in-the-loop approval

A Tool requiring approval suspends the durable logical execution without
settling the original execution AsyncResult. Approval notification is delivered
through the same Agent listener as `:approval_required`:

```ruby
agent = nil
agent = ResearchAgent.new(
  on_event: ->(event) {
    next unless event.type == :approval_required

    request = event.payload.fetch(:request)
    agent.approve_async(
      request.execution_id,
      approval_request_id: request.id,
      approved: true
    )
  }
)

result = agent.invoke("Perform the requested protected action")
```

Use `approve_async` inside the EventLoop callback; synchronous `approve` is
for an external thread that already has the durable approval identifiers.
Approval resume continues the same live Agent instance and AgentInvocation;
Runtime resolves that process-local owner through EventLoop rather than through a
shared Activation object. It is not an Agent reload boundary.

## Workflow basics

A Workflow is state-machine-driven and can halt at an explicit wait state:

```ruby
class ReviewContext
  include Phronomy::WorkflowContext
  field :draft,    type: :replace
  field :feedback, type: :replace
  field :approved, type: :replace, default: false
end

write_draft  = ->(state) { state.merge(draft: "Draft content") }
review_draft = ->(state) { state.merge(feedback: "Feedback on: #{state.draft}") }

persistence = Phronomy::PersistenceComposition.in_memory.workflow

workflow = Phronomy::Workflow.define(
  ReviewContext,
  persistence: persistence
) do
  initial :write
  state :write, action: write_draft
  state :review, action: review_draft
  wait_state :awaiting_approval
  state :finalize, action: ->(s) { s.merge(approved: true) }

  transition from: :write, to: :review
  transition from: :review, to: :awaiting_approval
  transition from: :awaiting_approval, on: :approve, to: :finalize
  transition from: :awaiting_approval, on: :reject, to: :write
  transition from: :finalize, to: :__finish__
end

state = workflow.invoke({draft: ""}, config: {workflow_instance_id: "doc-1"})
final = workflow.send_event(state: state, event: :approve)
puts final.approved
```

The injected Workflow checkpoint repository supplies `load`, `save`, and `delete`. `workflow_instance_id`
identifies the durable Workflow state and remains stable across resume. Each
concrete Runtime execution receives a separate internal `fsm_session_id`; the
application-level `session_id` remains ordinary caller/tracing metadata. Phronomy
holds owner-aware admission for `workflow_instance_id` from durable load through terminal
save so another local invocation cannot start from a stale snapshot while the
current owner is still committing.

A global Persistence backend can be configured when Agents and Workflows should
share one durable backend:

```ruby
stores = Phronomy::PersistenceComposition.in_memory
Phronomy.configure do |config|
  config.agent_store = stores.agent
  config.multi_agent_store = stores.multi_agent
  config.workflow_store = stores.workflow
end
```

Agent `new`/`create`, Team construction, and Workflow definitions use their configured store when they do
not inject an explicit `persistence:`. Workflow durability is fixed at the
application/Workflow-definition boundary; there is no per-invocation backend
switch.

Use `task_state` when a state starts an asynchronous operation and needs its
terminal result before proceeding. `start` returns the AsyncResult immediately;
`apply` updates the current Workflow context on EventLoop. Guards run after
successful application. Ordinary entry and transition actions remain synchronous.

```ruby runnable
class AnswerContext
  include Phronomy::WorkflowContext
  field :question, type: :replace, default: ""
  field :answer, type: :replace, default: nil
end

class ResearchAgent < Phronomy::Agent::Base
  agent_definition id: "research-agent", version: 1
  model "gpt-4o-mini"
  instructions "Research the question and return a concise answer."
end

my_agent = ResearchAgent.new
workflow = Phronomy::Workflow.define(AnswerContext) do
  initial :asking
  task_state :asking,
    start: ->(state) { my_agent.invoke_async(state.question) },
    apply: ->(state, result) { state.merge(answer: result.fetch(:output)) }
  transition from: :asking, to: :__finish__
end

answer = workflow.invoke(
  {question: "What is an asynchronous completion handle?"},
  config: {workflow_instance_id: "answer-example"}
)
puts answer.answer
```

Phronomy correlates completion to this execution and state entry, ignores stale
results after exit or reentry, and propagates start/source/apply failures to the
caller. A cancelled source cancels the Workflow observation; a failed source
retains its failure classification. External business events still use
`Workflow#signal` or `send_event`.

`task_state` is a live wait, while `wait_state` halts the current execution segment.
Pending Tasks are not persisted: attempting to restore a task-state snapshot
raises `WorkflowTaskResumeError`. Normal wait-state halt/resume remains supported.
Parent cancellation stops application of the result; cancelling the child itself
requires explicit controls passed by the application. See the
[task-state contract](architecture/dx05-workflow-task-state.md) for these boundaries.

Returning an AsyncResult from an ordinary entry/transition action remains an error.

## Agent as Tool

Expose a child Agent using `Phronomy::Tools::Agent.from_agent` rather than calling
a synchronous child Agent from a Tool worker:

```ruby
ResearchTool = Phronomy::Tools::Agent.from_agent(
  ResearchAgent,
  tool_name: "research",
  description: "Delegate research to the research Agent"
)

class OrchestratorAgent < Phronomy::Agent::Base
  agent_definition id: "orchestrator-agent", version: 1
  model "gpt-4o"
  instructions "Use the research Tool when research is required."
  tools(ResearchTool => nil)
end
```

Agent-backed Tools return control to EventLoop while the child lifecycle is
waiting. They do not occupy an OffloadPool worker merely to wait for a child
Agent result.

Each call owns and releases its fresh child Agent after physical work finishes.
Normal completion includes that release; a failed release preserves the result,
original error and child in `Tools::Agent::CleanupError`. See
[child lifetime and cleanup](architecture/agent-tool-child-lifetime.md) for
cancellation, approval and release-only retry rules.

## Filters

Filters can transform or reject values at Agent boundaries:

```ruby
class NoCreditCardFilter < Phronomy::Filter::Base
  def call(value, **_context)
    block!("Credit card numbers are not allowed") if value.match?(/\d{4}-\d{4}-\d{4}-\d{4}/)
    value
  end
end

agent.add_input_filter(NoCreditCardFilter.new)
```

Phronomy includes `PromptInjectionFilter` as a baseline pattern filter. It is not
a complete security policy for untrusted input.

## Persistent Knowledge and per-call context

Register durable Knowledge on the Agent:

```ruby
agent.add_knowledge(
  "Customer locale: ja-JP",
  metadata: {"origin" => "customer_profile"}
)
```

Request-scoped context can instead be supplied through `before_llm_input` using
`LLMInputPatch#segment_candidates`; those candidates enter Context Policy for the
specific call and are not persisted to the Journal.

## Model Context Protocol (MCP)

Phronomy targets MCP 1.x through the official `mcp` gem:

```ruby
search_tool = Phronomy::Tools::Mcp.from_server(
  "stdio://./mcp-server",
  tool_name: "web_search"
)

begin
  # use search_tool
ensure
  search_tool.close
end
```

See [MCP client](mcp-client.md) for schema, error, cancellation, and lifecycle
contracts.

## Next steps

- [Features and API stability](features.md)
- [Application recipes](application-recipes.md)
- [Runtime and concurrency](runtime-and-concurrency.md)
- [Architecture decisions](decisions/)
- [Migration guides](migrations/)
