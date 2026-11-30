# MCP client support

Phronomy supports the official `mcp` Ruby SDK **1.x**. MCP SDK 0.x is not supported.

## Transports

`Phronomy::Tools::Mcp.from_server` supports:

- `stdio://...`
- `http://...`
- `https://...`

For HTTP and HTTPS servers, Phronomy delegates to the MCP SDK's
`MCP::Client::HTTP` transport. RubyLLM already brings in `event_stream_parser`
for server-sent events. See the [HTTP dependency rationale](architecture/trust-acceptance-followup.md#http-dependency-correction)
for Phronomy's Faraday and Net::HTTP adapter requirements.

## Input-schema subset

Phronomy intentionally supports a strict subset of JSON Schema 2020-12 for MCP
Tool inputs.

Supported root keywords:

- `$schema`
- `type` (`object` only)
- `properties`
- `required`
- `title`
- `description`
- `additionalProperties` when omitted or `false`

Supported property types:

- `string`
- `integer`
- `number`
- `boolean`

Supported property keywords:

- `type`
- `description`
- `enum`
- `title`

The following validation keywords are accepted but ignored with a warning:

- `minimum`, `maximum`, `exclusiveMinimum`, `exclusiveMaximum`, `multipleOf`
- `minLength`, `maxLength`, `pattern`, `format`, `default`, `examples`

Unknown keywords, structural composition (`oneOf`, `anyOf`, `allOf`, `$ref`,
conditionals), arrays, nested objects, and nullable type arrays fail fast with
`Phronomy::ToolError` rather than silently changing the Tool contract.

When `additionalProperties` is omitted, the remote schema is accepted, but
Phronomy still exposes and accepts only names declared in `properties`.

`outputSchema` is detected and reported with a warning, but is not validated in
this phase.

## Errors and cancellation

- JSON-RPC errors raised by the SDK are converted to `Phronomy::ToolError`.
- MCP Tool results with `isError: true` are returned to the model as Tool error
  text so the model can correct its arguments.
- An expired HTTP session is reconnected for future calls. The failed Tool call
  is not replayed because Tool side effects are not assumed to be idempotent.
- Cancellation invalidates the current client and transport. The next call creates
  a new connection, preventing an abandoned SDK worker from sharing the old stdio
  stream with a new request.

## Transport ownership

Tool construction acquires transport capacity from the current Runtime before
calling the SDK. Discovery, each live connection and each replacement use a
distinct generation. A Runtime admits up to 100 reserved, open, queued,
closing or failed transports in aggregate. Exhaustion raises
`Phronomy::BackpressureError` before SDK construction. SDK constructors own
any internal allocations until they return a transport to Phronomy. Reading
the Tool class or inspecting existing cleanup handles starts no Runtime.

Calls and explicit close operations on one Tool are serialized. `tool.close`
closes the current connection on the calling thread, subject to the SDK's I/O
behavior. A cancelled call queues cleanup on the originating Runtime. If
submission raises, the caller attempts the same close inline. Both paths use
one claim on the generation. A later call by the application may open a fresh
connection while the previous generation remains in custody, subject to the
same capacity limit. After Runtime draining begins, new calls and acquisitions
raise `Phronomy::RuntimeShutdownError`.

An explicit close checks older detached generations without waiting for them.
If any remain, it raises `Phronomy::Tools::Mcp::CleanupError`. Its `pending`
array snapshots the affected generations and their primary and close errors.
A discovery, connect or reconnect failure accompanied by a close failure
raises the same error with the primary cause. An SDK cancellation still raises
`Phronomy::CancellationError`; its cleanup outcome remains accessible through
the Tool's handle. For a session-bearing HTTP transport, the adapter also checks
the response to the SDK's DELETE. For stdio, the SDK owns process and pipe
shutdown. Verifying an external process or server beyond these observations
requires separate evidence.

### Handling a Tool result and cleanup separately

A host can preserve a successful business value or its error while recording
a cleanup obligation. For example, this helper performs exactly one search
against a configured server and returns the three outcomes to its caller.

```ruby
require "phronomy"

def search_docs(server_uri, query)
  value = operation_error = cleanup_error = tool = nil
  begin
    tool = Phronomy::Tools::Mcp.from_server(server_uri, tool_name: "search_docs")
    value = tool.call({query: query})
  rescue Phronomy::Tools::Mcp::CleanupError => error
    operation_error = error.primary_error
    cleanup_error = error
  rescue StandardError => error
    operation_error = error
  ensure
    if tool && cleanup_error.nil?
      begin
        tool.close
      rescue Phronomy::Tools::Mcp::CleanupError => error
        cleanup_error = error
      end
    end
  end
  {value: value, operation_error: operation_error, cleanup_error: cleanup_error}
end
```

Earlier versions suppressed SDK close errors and returned from `close` after
checking only the current connection. Applications that use a single `ensure`
should capture cleanup errors separately to preserve the business outcome.
A factory can fail before returning a Tool. Its `error.cleanup_handle` and the
originating Runtime both retain the resource.

### Management after a failed close

The host can inspect
`Phronomy::Tools::Mcp.cleanup_handles(runtime: original_runtime)` after
shutdown, even when another Runtime has become the default. Each handle's
`pending` snapshot identifies its transport generation, origin, state and errors.
An open transport can be closed through `handle.close`, which uses the original
Tool's call mutex. This may wait for a call already in progress.
`handle.finish_queued(generation)` can perform an unstarted first close on
the management thread. Its Boolean result reports whether that thread claimed
the attempt. Re-read `pending` for the result. A running attempt retains its
claim until the SDK call returns.

For a finished, failed close, pass a process-local offer to an identified
recipient. The recipient keeps the offer, calls `accept!` itself and assumes
responsibility for the exact transport. For example, a host may already have a
session administrator for one configured endpoint. The administrator's
`receipts` collection retains incoming offers before acceptance.

```ruby
class SessionAdministrator
  attr_reader :receipts

  def initialize
    @receipts = []
  end

  def accept_failed_transport(handle, generation)
    offer = handle.offer_failed(generation, receiver: self)
    receipts << offer
    offer.accept!(receiver: self)
  end
end
```

Only a completed, failed close is eligible. Preparing an offer leaves the
Runtime's obligation intact. A matching acceptance removes that generation
from the Runtime and returns the original SDK transport, generation, errors,
origin and the HTTP session ID when observable immediately before close.
Repeated acceptance by the same recipient returns the same receipt. Keep these
process-local capabilities and session identifiers out of logs and persistent
error reports. Routine snapshots omit the session identifier, headers and URL
credentials. Use trusted endpoint configuration for any external reconciliation.

The adapter never issues a second SDK close against a failed generation. For
session-bearing HTTP, a Faraday response observer installed through the SDK's
HTTP constructor records the numeric result of the original DELETE when its
session ID matches. HTTP 200 and 204 acknowledge termination. HTTP 404 reports
the session already absent. These are server protocol statements. HTTP 202
accepts work for later completion, and 405 refuses client-initiated termination.
Either response, or a known session without a matching response, raises
`CleanupError` with the retained cause code `mcp.session_termination_unconfirmed`.
An SDK error such as HTTP 503 preserves its original exception. No additional
probe or DELETE is sent by the adapter. Routine snapshots record `http_status`,
with `nil` for missing observations, and the accepted recipient receives the
original session identifier even when the SDK already cleared its local copy.

For HTTP without an assigned session, the adapter relies on local SDK closure.
For stdio, a failed close can occur after partial pipe or process cleanup.
Resolving either kind of failure requires transport-specific evidence. An
accepted transfer records custody and leaves the actual cleanup to the
recipient. Neither cleanup nor transfer replays a Tool invocation.

An interrupt during an SDK handshake or close still reaches the calling thread.
The registry keeps the exact transport and the close error if the physical close
unwinds without confirming release. Management can then offer that finished
attempt to a receiver. The SDK constructors used here allocate a handle before
connecting. The allocation and local ownership update finish together before an
asynchronous interrupt is delivered, so the corresponding handshaking or
cleanup path can find the handle.
