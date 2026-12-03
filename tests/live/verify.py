#!/usr/bin/env python3
"""Checks what scripts/live-test.sh sent: in the collector's JSON file (every
OTLP request it received) and through Jaeger's HTTP API.

    verify.py TRACES_JSONL JAEGER_URL QUICKSTART_OUTPUT FRONTEND_LOG BACKEND_LOG
"""

import json
import re
import sys
import time
import urllib.request

traces_file, jaeger, quickstart_out, frontend_log, backend_log = sys.argv[1:6]
failures = []


def check(name, ok, detail=""):
    print(("ok   " if ok else "FAIL ") + name + (f": {detail}" if detail and not ok else ""))
    if not ok:
        failures.append(name)


def attrs(items):
    out = {}
    for item in items or []:
        value = item["value"]
        out[item["key"]] = next(iter(value.values())) if value else None
    return out


def spans_from_file():
    spans = []
    raw = open(traces_file, encoding="utf-8").read()
    for line in raw.splitlines():
        if not line.strip():
            continue
        for rs in json.loads(line).get("resourceSpans", []):
            service = attrs(rs["resource"].get("attributes")).get("service.name")
            for ss in rs.get("scopeSpans", []):
                for span in ss.get("spans", []):
                    span["service"] = service
                    span["scope"] = ss.get("scope", {}).get("name")
                    span["attrs"] = attrs(span.get("attributes"))
                    spans.append(span)
    return spans, raw


# The collector writes asynchronously; wait until the spans of the last
# request are there.
deadline = time.time() + 30
while True:
    try:
        spans, raw = spans_from_file()
    except (FileNotFoundError, json.JSONDecodeError):
        spans, raw = [], ""
    if any(s["traceId"] == "6bf92f3577b34da6a3ce929d0e0e4736" and s["service"] == "notes-backend"
           for s in spans) or time.time() > deadline:
        break
    time.sleep(0.5)
by_trace = {}
for span in spans:
    by_trace.setdefault(span["traceId"], []).append(span)
print(f"collector file: {len(spans)} spans in {len(by_trace)} traces")


def one_tree(trace, root_parent=None):
    ids = {s["spanId"] for s in trace}
    roots = [s for s in trace if s.get("parentSpanId", "") in ("", root_parent)]
    orphans = [s for s in trace if s.get("parentSpanId", "") not in ids | {"", root_parent}]
    return len(roots) == 1 and not orphans


def named(trace, name, service):
    found = [s for s in trace if s["name"] == name and s["service"] == service]
    return found[0] if len(found) == 1 else None


# 1. The quickstart: four spans of one trace, all delivered.
out = open(quickstart_out, encoding="utf-8").read()
check("quickstart reply", "reply: note 1" in out, out)
check("quickstart delivered 4, dropped 0, failed 0",
      "delivered 4, dropped 0, failed 0" in out, out)
match = re.search(r"trace ([0-9a-f]{32})", out)
qs = by_trace.get(match.group(1), []) if match else []
check("quickstart trace has its 4 spans", len(qs) == 4, str([s["name"] for s in qs]))
check("quickstart spans form one tree", one_tree(qs))
check("quickstart names", sorted(s["name"] for s in qs)
      == ["GET", "GET /notes/:id", "load note", "quickstart"], str([s["name"] for s in qs]))

# 2. The cross-service trace, continued from the caller's traceparent.
t1 = by_trace.get("4bf92f3577b34da6a3ce929d0e0e4736", [])
check("cross-service trace has 5 spans", len(t1) == 5,
      str([(s["service"], s["name"]) for s in t1]))
page = named(t1, "GET /pages/:id", "pages-frontend")
render = named(t1, "render page", "pages-frontend")
call = named(t1, "GET", "pages-frontend")
served = named(t1, "GET /notes/:id", "notes-backend")
query = named(t1, "SELECT notes", "notes-backend")
check("every span of the chain is there", None not in (page, render, call, served, query))
if None not in (page, render, call, served, query):
    check("frontend continues the caller's span", page["parentSpanId"] == "00f067aa0ba902b7")
    check("tracestate is passed on", page.get("traceState") == "okkama=live"
          and served.get("traceState") == "okkama=live")
    check("render is a child of the page", render["parentSpanId"] == page["spanId"])
    check("the HTTP call is a child of render", call["parentSpanId"] == render["spanId"])
    check("backend continues the call's span (traceparent on the wire)",
          served["parentSpanId"] == call["spanId"])
    check("the query is a child of the backend span", query["parentSpanId"] == served["spanId"])
    check("kinds: server, internal, client, server, internal",
          [page["kind"], render["kind"], call["kind"], served["kind"], query["kind"]] == [2, 1, 3, 2, 1])
    check("child spans lie within their parents",
          int(page["startTimeUnixNano"]) <= int(call["startTimeUnixNano"])
          <= int(served["startTimeUnixNano"]) <= int(served["endTimeUnixNano"])
          <= int(call["endTimeUnixNano"]) <= int(page["endTimeUnixNano"]))
    check("attributes of the server span",
          page["attrs"] == {"http.request.method": "GET", "http.route": "/pages/:id",
                            "url.scheme": "http", "http.response.status_code": "200"}, str(page["attrs"]))
    check("attributes of the client span",
          call["attrs"] == {"http.request.method": "GET", "url.scheme": "http",
                            "server.address": "127.0.0.1", "server.port": call["attrs"].get("server.port"),
                            "http.response.status_code": "200"}
          and int(call["attrs"]["server.port"]) > 0, str(call["attrs"]))
    check("resource and scope", page["scope"] == "okkama-opentelemetry")

# 3. Errors: a 404 is a client-span error only; a failure is an error on both sides.
t2 = by_trace.get("5bf92f3577b34da6a3ce929d0e0e4736", [])
t3 = by_trace.get("6bf92f3577b34da6a3ce929d0e0e4736", [])
c2, s2 = named(t2, "GET", "pages-frontend"), named(t2, "GET /notes/:id", "notes-backend")
check("404: client span error, backend span unset",
      bool(c2 and s2) and c2["status"].get("code") == 2 and s2["status"].get("code", 0) == 0
      and s2["attrs"].get("http.response.status_code") == "404")
s3 = named(t3, "GET /notes/:id", "notes-backend")
p3 = named(t3, "GET /pages/:id", "pages-frontend")
check("failure: backend span error with exception event",
      bool(s3) and s3["status"].get("code") == 2
      and any(e["name"] == "exception" for e in s3.get("events", [])), json.dumps(s3)[:400])
check("failure: frontend answers 500 as an error",
      bool(p3) and p3["status"].get("code") == 2
      and p3["attrs"].get("http.response.status_code") == "500")

# 4. Nothing sensitive or unbounded by default.
for secret in ["SECRET-QUERY", "SECRET-TOKEN", "SECRET-COOKIE"]:
    check(f"{secret} is not exported", secret not in raw)
forbidden = {"url.full", "url.query", "url.path", "client.address", "user_agent.original",
             "http.request.body.size"}
keys = {k for s in spans for k in s["attrs"]}
check("no URL, query, address or header attributes", not (keys & forbidden)
      and not any(k.startswith("http.request.header") for k in keys), str(sorted(keys)))

# 5. Concurrency and shutdown flush: 40 concurrent requests, every trace complete.
pages = [t for t in by_trace.values()
         if any(s["name"] == "GET /pages/:id" for s in t) and t is not t1 and t is not t2 and t is not t3]
complete = [t for t in pages if len(t) == 5 and one_tree(t)]
check("at least 40 more page traces, all complete (5 spans, one tree)",
      len(pages) >= 40 and len(complete) == len(pages), f"{len(complete)} of {len(pages)}")
for log, name in [(frontend_log, "frontend"), (backend_log, "backend")]:
    text = open(log, encoding="utf-8").read()
    check(f"{name} flushed at shutdown, nothing dropped or failed",
          re.search(r"dropped 0, failed 0", text) is not None, text)

# 6. Jaeger shows the cross-service trace with both services.
data = []
deadline = time.time() + 30
while time.time() < deadline:
    try:
        with urllib.request.urlopen(f"{jaeger}/api/traces/4bf92f3577b34da6a3ce929d0e0e4736",
                                    timeout=10) as reply:
            data = json.load(reply).get("data", [])
    except Exception:  # noqa: BLE001 - not there yet
        data = []
    if data and len(data[0]["spans"]) == 5:
        break
    time.sleep(1)
if data:
    trace = data[0]
    services = sorted({p["serviceName"] for p in trace["processes"].values()})
    check("Jaeger has the trace's 5 spans", len(trace["spans"]) == 5)
    check("Jaeger shows both services", services == ["notes-backend", "pages-frontend"], str(services))
    ids = {s["spanID"] for s in trace["spans"]}
    linked = [s for s in trace["spans"]
              if any(r["refType"] == "CHILD_OF" and r["spanID"] in ids for r in s.get("references", []))]
    check("Jaeger links 4 spans to parents inside the trace", len(linked) == 4, str(len(linked)))
else:
    check("Jaeger has the trace", False, "not found")

print(f"{len(failures)} failure(s)")
sys.exit(1 if failures else 0)
