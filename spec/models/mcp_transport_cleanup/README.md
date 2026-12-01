# MCP transport cleanup custody

A Runtime reserves capacity before a factory constructs a transport. An open generation retains that reservation until construction fails, its physical close succeeds or a designated recipient acknowledges a finished close failure. The adapter's business result and the cleanup receipt have separate owners.

![Runtime custody of one generation](registry.svg)

![Caller observations and management acknowledgement](caller-recipient.svg)

## Implementation correspondence

The original registry implementation is commit `e313046e46dd6b5a8fce9f1d9e44da0d6ce1a6a7`. The integrated transport changes at `c6a2a1740` refine its close decision. The model tracks at most two fresh generations, two eligible recipient identities, one business invocation per generation and capacity one or two. The Ruby registry admits up to 100 generations. The bound permits a second generation to compete for capacity while a prior generation still needs attention.

| Model transition | Implementation behavior |
| --- | --- |
| Reserve and build | `McpTransportRegistry#acquire` reserves under the mutex. A constructor exception releases the reservation. |
| Business and detach | An explicit Tool call has a success or cancellation result. Explicit close, factory failure and cancellation enter the same queued-close state with the primary-error fact. |
| Claim | The worker, inline fallback and `finish_queued` race for one mutex-protected transition to closing. The model merges their identical successful state change. Losers leave the generation untouched. |
| Physical return | `run_close` records a failed attempt or forgets a successfully closed transport. A failure while reading the SDK session ID also counts as a failed physical attempt, so the claim count bounds actual SDK close calls. |
| Offer and accept | Only an entry with a finished failure can be offered. The named recipient accepts the exact generation, receives its primary and cleanup error facts, and takes custody. Wrong-recipient rejection and repeated matching acceptance leave the registry and cached receipt unchanged. |
| Drain | Closing admission prevents new reservations and calls. Resource cleanup can continue. |

The model represents the transport by its generation, error presence by Boolean values and the public receipt by generation, recipient and error facts. Repeated matching acceptance checks the previously issued receipt. Repeated observation, identical offers and rejected calls are stuttering steps. It omits arbitrary SDK behavior, physical pipe or server cleanup after transfer, waiter timeouts, process loss, secret redaction, registry identity across Runtimes and multiple sequential business calls on the same generation. Ruby tests cover concrete identities and I/O. The model assumes an accurate success signal at the physical-return transition. For an HTTP transport with an exposed session ID, the integrated adapter requires a matching DELETE response with status 200, 204 or 404. A 202 or 405 response, or missing confirmation, follows the failure branch even if the SDK returned normally. Interrupted operations and the HTTP status classifier are additional Ruby test obligations.

## Checks

The 19 configurations include two exhaustive bounded safety checks, two conditional progress checks, nine deliberately broken policies, three missing-progress-premise cases and three reachable-state witnesses. Each mutation and witness names the particular invariant it should violate. Missing-premise checks require a temporal counterexample.

Safety covers capacity before construction, closed admission, a single physical claim, unchanged business-call count, registry custody through failed close and outstanding offer, and the exact recipient's receipt. Progress starts when a close is queued and assumes a claimant is scheduled, the SDK returns or raises, and a recipient cooperates when management transfer is necessary. An open transport may remain open indefinitely.

Run with TLC 1.7.4 and an output directory outside this source directory.

```sh
python3 spec/models/mcp_transport_cleanup/run_checks.py \
  --jar /path/to/tla2tools-1.7.4.jar --output /tmp/mcp-cleanup-checks
```

The runner verifies the pinned JAR and individual configurations, records each exit status and trace, and compares all source hashes before and after the run. Regenerate the figures with Graphviz using `dot -Tsvg registry.dot -o registry.svg` and `dot -Tsvg caller-recipient.dot -o caller-recipient.svg` from this directory.
