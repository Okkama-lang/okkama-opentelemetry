# okkama-opentelemetry

OpenTelemetry tracing for [Okkama](https://github.com/Okkama-lang/okkama): spans, W3C trace
context over HTTP, and export to an OpenTelemetry Collector over OTLP/HTTP in bounded batches.
Pure Okkama over the standard library (std `http`, `web`, `json`, `async`): no native code, no
Rust, nothing to compile but Okkama.

Status: 0.1.0, work in progress on branch `work/opentelemetry-package`. Not released, not tagged.
Traces only: no metrics or logs signal.

License: MIT OR Apache-2.0, at your option; see [License](#license).

## Requirements and compatibility

| Component | Version | Notes |
|---|---|---|
| Okkama / Blade | 0.7.2 (released archives) | |
| OTLP | OTLP/HTTP with JSON encoding (`application/json`, `POST /v1/traces`) | protobuf and gRPC are not implemented |
| OpenTelemetry Collector | contrib 0.166.0 | tested live; any OTLP/HTTP receiver should work |
| Jaeger | 2.23.0 | tested live, behind the collector |
| Live tests | Docker, `curl`, `python3` | images pinned by tag |

| Platform | Unit tests, clean Blade project | Live Collector + Jaeger |
|---|---|---|
| macOS arm64 | verified locally | verified locally (Docker Desktop) |
| Linux x86_64 | CI on `ubuntu-24.04`; also locally from a clean clone with the released Linux archive in Docker (amd64 emulation) | CI on `ubuntu-24.04` |

CI: [GitHub Actions](https://github.com/Okkama-lang/okkama-opentelemetry/actions/workflows/ci.yml)
([.github/workflows/ci.yml](.github/workflows/ci.yml)) on every push and pull request: the checks
and unit tests with the released Okkama 0.7.2 (sha256 checked), and the live run against the
Collector and Jaeger on `ubuntu-24.04`.

## Install

A Blade dependency like any other:

```sh
blade add opentelemetry https://github.com/Okkama-lang/okkama-opentelemetry 0.1.0
```

or from a local checkout, in your `blade.toml`:

```toml
[dependencies]
opentelemetry = { path = "../okkama-opentelemetry", version = "0.1.0" }
```

`blade sync` installs it into `pkg/opentelemetry`. Three modules:

| Import | Holds |
|---|---|
| `pkg/opentelemetry/src/trace` | `Tracer`, `Span`, `SpanContext`, `Traceparent`, `Resource`, `SpanLimits`, `RecordedSpans` |
| `pkg/opentelemetry/src/otlp` | `OtlpHttpExporter`, `BatchSpans`, `OtlpTraces` |
| `pkg/opentelemetry/src/http` | `Traced` (server spans for std `web`), `TracedClient` (client spans) |

From a clean checkout, `scripts/check.sh` builds the examples in fresh Blade projects with a copy
of this repository as their dependency, and `scripts/live-test.sh` runs them, see [Tests](#tests).

## Quickstart

This is `examples/quickstart.ok`. `scripts/live-test.sh` runs it through `blade run` in a clean
Blade project against a real collector and checks that its four spans arrived as one trace
(`scripts/check.sh` checks that the block below is that file, byte for byte). It sends to
`OTEL_EXPORTER_OTLP_ENDPOINT`, `http://127.0.0.1:4318` unless set.

<!-- quickstart:begin -->
```okkama
module quickstart;

import "pkg/opentelemetry/src/trace" take Tracer, Resource, Span;
import "pkg/opentelemetry/src/otlp" take OtlpHttpExporter, BatchSpans;
import "pkg/opentelemetry/src/http" take Traced, TracedEndpoint, TracedClient;
import "web/app" take WebApplication;
import "web/routing" take WebRoutes, Get;
import "web/request" take WebRequest;
import "web/reply" take TextReply;
import "http/message" take Responding;
import "http/client" take HttpClient;
import "http/endpoint" take LoopbackEndpoints;
import "os/environment" take Environment;
import "time/duration" take Duration;
import "io/stdout" take Stdout;

// An endpoint that is handed its request's span.
object Notes does TracedEndpoint {
    // The notes.
    Notes();

    // A note, with a child span for loading it.
    async reply(request is WebRequest, span is Span) is Responding {
        let id = request.path().int("id");
        span.set("note.id", id);
        let load = span.child("load note");
        load.end();
        TextReply("note " + id.string());
    }
}

async main() is int {
    let out = Stdout();
    let base = Environment()
        .maybe("OTEL_EXPORTER_OTLP_ENDPOINT")
        .text() else "http://127.0.0.1:4318";

    // Spans go to the collector in batches, from a task of their own.
    let batch = BatchSpans(exporter: OtlpHttpExporter(endpoint: base + "/v1/traces"));
    let run is async () is void = batch.run;
    let exporting = spawn run();
    let tracer = Tracer(
        resource: Resource(service: "quickstart", version: "0.1.0"),
        processor: batch
    );

    // A traced endpoint, served on a free loopback port.
    let routes = WebRoutes(
        Get(
            path: "/notes/:id",
            endpoint: Traced(tracer: tracer, route: "/notes/:id", endpoint: Notes()).reply
        )
    );
    let server = (await WebApplication(routes).server("127.0.0.1", 0)).started();

    // A span of our own, and an HTTP call inside it: the call carries the
    // trace to the endpoint in its traceparent header.
    let span = tracer.span("quickstart");
    let client = TracedClient(client: HttpClient(endpoints: LoopbackEndpoints()));
    let reply = await client.get(
        url: "http://127.0.0.1:" + server::Local::port.string() + "/notes/1",
        parent: span
    );
    out.writeln("reply: ", await reply.text());
    span.end();
    await server.drain(limit: Duration(seconds: 5.rat()));

    // Export what is left before exiting, within five seconds.
    await batch.shutdown(limit: Duration(seconds: 5.rat()));
    exporting.cancel();
    out.writeln("trace ", span.context().trace());
    out.writeln(
        "delivered ",
        batch.delivered(),
        ", dropped ",
        batch.dropped(),
        ", failed ",
        batch.failed()
    );
    out.writeln(batch.last_failure() else "no export failed");
    0;
}
```
<!-- quickstart:end -->

It prints, with another trace id:

```text
reply: note 1
trace f3a9ff2fb1763062a1dec3b896af122a
delivered 4, dropped 0, failed 0
no export failed
```

`examples/frontend.ok` and `examples/backend.ok` are two services of one trace: the frontend's
endpoint calls the backend through `TracedClient`; both export to the collector and flush on
SIGTERM.

## Spans

```okkama
let tracer = Tracer(resource: Resource(service: "checkout", version: "1.4.0"), processor: batch);
let span = tracer.span("charge card");              // a new trace
span.set("payment.method", "card");                 // string, int, float or bool
let call = span.child("call bank", SpanKind.client);
call.event("retry", ["attempt": "2"]);
call.failed(error);                                  // status error + an `exception` event
call.end();
span.end();
```

- `Tracer.span` starts a trace; `Span.child` and `Tracer.continued(name, parent: SpanContext)`
  continue one. Ids come from `SecureRandom` (any `Randomizing` can be given, e.g. a seeded one in
  tests); times from the `Timing` clock.
- A span ends once: `end()` hands it to the processor, later calls do nothing, and a span that goes
  out of scope without `end()` ends then (it is a resource with a `destroy`), also when its
  scope fails.
- Status stays unset unless the code says `succeeded()` or `failed(…)`.
- `SpanLimits(attributes: 128, events: 128, value_length: 1024)` by default: past the counts,
  attributes and events are dropped and counted (`droppedAttributesCount`,
  `droppedEventsCount`); longer strings are cut.
- Sampling: every new trace is sampled; a continued trace follows the caller's sampled flag (an
  unsampled parent makes spans that record and export nothing but still propagate).

### Context goes where you pass it

Okkama has no hidden context: a span reaches a callee, another task or another service because it
is passed on. Give a `Span` (or its `SpanContext`) to the object that does the work, including
one started with `spawn`; across HTTP, `TracedClient` writes `traceparent` (and `tracestate`)
and `Traced` reads them.

```okkama
let steps is @Future<string> = parts.map() -> part {
    Step(span: root.child("step")).run(part);
};
```

`Traceparent(header:, state:).context()` reads W3C trace context; a malformed header gives no
context, so the request starts a new trace. `SpanContext.traceparent()` writes one.

## HTTP

Server side, an endpoint that does `TracedEndpoint` gets its request's span:

```okkama
object Notes does TracedEndpoint {
    async reply(request is WebRequest, span is Span) is Responding { … }
}
Get(path: "/notes/:id", endpoint: Traced(tracer: tracer, route: "/notes/:id", endpoint: Notes()).reply)
```

`Traced` continues the caller's trace (or starts one), names the span `GET /notes/:id`, kind
server, records the status code, and marks 5xx answers and failures as errors (a web `Exception`
keeps its status; any other error is 500 with an `exception` event).

Client side, `TracedClient(client:)` wraps any `Exchanging` (an `HttpClient`) and makes each call
a client span that is a child of the span given, with `traceparent` on the request. 4xx, 5xx and
failures mark it as an error.

**What is exported by default.** Only bounded, non-sensitive attributes: `http.request.method`
(methods outside the standard set as `_OTHER`), `http.route` (the pattern given to `Traced`, never
the path), `url.scheme`, `http.response.status_code`, and on client spans `server.address` and
`server.port`. Never the full URL, path or query, header fields (`Authorization`, `Cookie`, …),
bodies or the client's address. Add what a span needs with `span.set`. The live test sends a
token, a cookie and a query secret and checks that none of them reaches the collector.

## Export

```okkama
let batch = BatchSpans(exporter: OtlpHttpExporter(endpoint: "http://127.0.0.1:4318/v1/traces"));
let run is async () is void = batch.run;
let exporting = spawn run();
…
await batch.shutdown(limit: Duration(seconds: 5.rat()));
exporting.cancel();
```

- `spawn batch.run()` is refused by Okkama 0.7.2 (only a fresh receiver or a bound action value
  can be spawned), hence the `let run is async () is void = batch.run;` line (Okkama #1288).
- **Bounded batching.** `BatchSpans(capacity: 2048, batch: 512, delay: 1 s)`: a span that ends
  is queued without waiting; past `capacity` it is dropped and counted. `run()` exports at most
  `batch` spans per request every `delay`.
- **Backpressure.** An export that waits (a slow collector, retries) never holds up the program:
  new spans fill the queue meanwhile, and its bound keeps memory flat; what does not fit is
  dropped and counted. `OtlpHttpExporter` limits each attempt to `timeout` (10 s), retries 429,
  502, 503, 504, timeouts and connection failures up to `attempts` (5) times with doubling
  `backoff` (0.5 s) or the collector's `Retry-After` (seconds, at most 30 s), and fails a batch at
  once on any other answer. OTLP partial success is read: refused spans are counted.
- **Deadline and shutdown flush.** `flush()` exports what is queued now; `shutdown(limit:)` stops
  taking spans, exports the rest within `limit`, and counts what is left as dropped (and a batch
  cut short by the deadline as failed).
- **Counts.** `delivered()`, `dropped()`, `failed()`, `rejected()`, `queued()` and
  `last_failure()` tell what happened, e.g. for a log line at shutdown or for metrics.
- `headers:` go with every request (for a collector that wants a token) and are never exported.
- The exporter's default client may connect to loopback and private addresses (a collector is
  usually a local agent or sidecar). `TracedClient` keeps std's default of public addresses only
  unless given a client.

## Limits

- Traces only; OTLP/HTTP JSON only (no protobuf, no gRPC, no compression).
- One process: spans of a worker process started by `spawn` of a synchronous action are not
  collected (pass its result back and record it in the awaiting task).
- No samplers but parent-based always-on; no span links; no resource detection beyond what you
  give `Resource`.
- Retry-After as an HTTP date is not read (treated as no hint).

## Tests

```sh
scripts/install-okkama.sh 0.7.2 macos-aarch64 "$PWD/.test/okkama"   # or linux-x86_64; checks the .sha256
export PATH="$PWD/.test/okkama/bin:$PATH"
scripts/check.sh       # fmt, check, lint, unit tests, README, clean Blade projects
scripts/live-test.sh   # real Collector and Jaeger in Docker
```

- **Unit tests** (`okkama run -t`): next to the code in `src/` (trace context parsing and
  writing, methods, Retry-After, partial success) and in `tests/`: `spans.ok` (exact OTLP JSON with
  seeded ids and a manual clock, end once and at scope end, limits, remote and unsampled parents,
  context into four concurrent tasks), `export.ok` (a stub collector on loopback: retry of 503 and
  429, partial success, a refused batch, a silent collector, token header; the batch processor's
  bound, drops while an export waits, shutdown deadline, the periodic loop), `http.ok` (two
  services over real HTTP on loopback: one trace with `traceparent` on the wire, 404 and failure
  statuses, default attributes only).
- **Live integration** (`scripts/live-test.sh`) starts Jaeger and the contrib Collector, runs the
  quickstart, starts the two example services, sends requests with known `traceparent` and
  `tracestate` (plus a secret token, cookie and query) and 40 concurrent ones, stops both services
  with SIGTERM, then checks with `tests/live/verify.py`, in the collector's JSON output and through
  Jaeger's API: the quickstart's trace, the five-span cross-service trace (parents, kinds, timing,
  attributes, tracestate), error statuses, that no secret and no URL/address attribute was
  exported, that all 40 concurrent traces are complete, and that both services flushed at
  shutdown with nothing dropped or failed.

## License

Licensed under either of

- Apache License, Version 2.0 ([LICENSE-APACHE](LICENSE-APACHE) or
  <https://www.apache.org/licenses/LICENSE-2.0>)
- MIT license ([LICENSE-MIT](LICENSE-MIT) or <https://opensource.org/licenses/MIT>)

at your option.

Unless you explicitly state otherwise, any contribution intentionally submitted for inclusion in
this package by you, as defined in the Apache-2.0 license, shall be dual licensed as above, without
any additional terms or conditions.
