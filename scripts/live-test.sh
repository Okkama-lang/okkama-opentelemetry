#!/usr/bin/env bash
# Live integration: real OpenTelemetry Collector and Jaeger in Docker.
#
#  1. starts Jaeger (JAEGER_VERSION, 2.23.0) and the contrib Collector
#     (COLLECTOR_VERSION, 0.166.0) on a private Docker network; the collector
#     takes OTLP/HTTP on 127.0.0.1:$OKKAMA_OTEL_COLLECTOR_PORT (14318), writes
#     every request to a JSON file and forwards it to Jaeger;
#  2. runs the README quickstart through `blade run` in a clean Blade project;
#  3. starts examples/backend.ok and examples/frontend.ok (each built in a
#     clean Blade project), sends requests with known traceparent headers,
#     then stops both with SIGTERM, so their remaining spans go out in the
#     shutdown flush;
#  4. checks the collector's file and Jaeger's HTTP API (tests/live/verify.py).
#
# Needs okkama and blade (0.7.5) on PATH, docker, curl and python3. Containers,
# network and servers are removed on exit.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
collector_version="${COLLECTOR_VERSION:-0.166.0}"
jaeger_version="${JAEGER_VERSION:-2.23.0}"
otlp_port="${OKKAMA_OTEL_COLLECTOR_PORT:-14318}"
jaeger_port="${OKKAMA_OTEL_JAEGER_PORT:-16687}"
front_port="${OKKAMA_OTEL_FRONTEND_PORT:-19600}"
back_port="${OKKAMA_OTEL_BACKEND_PORT:-19601}"
work="$here/.test/live"
tag="okkama-otel-live-$$"
rm -rf "$work"
mkdir -p "$work/out"
chmod 777 "$work/out"

quickstart="$("$here/scripts/blade-project.sh" "$work/quickstart" examples/quickstart.ok)"
backend="$("$here/scripts/blade-project.sh" "$work/backend" examples/backend.ok)"
frontend="$("$here/scripts/blade-project.sh" "$work/frontend" examples/frontend.ok)"
for app in "$quickstart" "$backend" "$frontend"; do (cd "$app" && blade build); done

pids=()
cleanup() {
    for pid in ${pids[@]+"${pids[@]}"}; do kill "$pid" 2>/dev/null || true; done
    docker rm -f "$tag-collector" "$tag-jaeger" >/dev/null 2>&1 || true
    docker network rm "$tag" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker network create "$tag" >/dev/null
docker run -d --name "$tag-jaeger" --network "$tag" --network-alias jaeger \
    -p "127.0.0.1:$jaeger_port:16686" "jaegertracing/jaeger:$jaeger_version" >/dev/null
cp "$here/tests/live/collector.yaml" "$work/collector.yaml"
chmod 644 "$work/collector.yaml"
docker run -d --name "$tag-collector" --network "$tag" \
    -p "127.0.0.1:$otlp_port:4318" \
    -v "$work/collector.yaml:/etc/otelcol/config.yaml:ro" -v "$work/out:/out" \
    "otel/opentelemetry-collector-contrib:$collector_version" --config=/etc/otelcol/config.yaml >/dev/null
collector="http://127.0.0.1:$otlp_port"
for _ in $(seq 60); do
    curl -fs -o /dev/null -X POST -H 'Content-Type: application/json' -d '{}' "$collector/v1/traces" && break
    sleep 0.5
done
curl -fs -o /dev/null -X POST -H 'Content-Type: application/json' -d '{}' "$collector/v1/traces" \
    || { docker logs "$tag-collector"; exit 1; }
for _ in $(seq 60); do curl -fs -o /dev/null "http://127.0.0.1:$jaeger_port/api/services" && break; sleep 0.5; done

echo "== quickstart (blade run)"
(cd "$quickstart" && OTEL_EXPORTER_OTLP_ENDPOINT="$collector" blade run) | tee "$work/quickstart.txt"

echo "== frontend and backend"
(cd "$backend" && PORT="$back_port" OTEL_EXPORTER_OTLP_ENDPOINT="$collector" exec okkama exec target/app.spb) \
    > "$work/backend.log" 2>&1 &
pids+=($!)
(cd "$frontend" && PORT="$front_port" BACKEND_URL="http://127.0.0.1:$back_port" \
    OTEL_EXPORTER_OTLP_ENDPOINT="$collector" exec okkama exec target/app.spb) > "$work/frontend.log" 2>&1 &
pids+=($!)
for _ in $(seq 50); do
    curl -s -o /dev/null "http://127.0.0.1:$front_port/pages/1" && curl -s -o /dev/null "http://127.0.0.1:$back_port/notes/1" && break
    sleep 0.2
done
call() {  # trace-id expected-status path
    local code
    code="$(curl -s -o /dev/null -w '%{http_code}' \
        -H "traceparent: 00-$1-00f067aa0ba902b7-01" -H "tracestate: okkama=live" \
        -H "Authorization: Bearer SECRET-TOKEN" -H "Cookie: sid=SECRET-COOKIE" \
        "http://127.0.0.1:$front_port$3")"
    [[ "$code" == "$2" ]] || { echo "GET $3: $code, expected $2" >&2; exit 1; }
}
call 4bf92f3577b34da6a3ce929d0e0e4736 200 "/pages/2?session=SECRET-QUERY"
call 5bf92f3577b34da6a3ce929d0e0e4736 404 "/pages/7"
call 6bf92f3577b34da6a3ce929d0e0e4736 500 "/pages/13"
# 40 requests, 8 at a time, each its own trace.
seq 40 | xargs -P 8 -I{} curl -s -o /dev/null "http://127.0.0.1:$front_port/pages/1"

# SIGTERM: both stop serving and export what they hold within 5 s.
for pid in "${pids[@]}"; do kill -TERM "$pid"; done
for pid in "${pids[@]}"; do wait "$pid" || true; done
pids=()
cat "$work/frontend.log" "$work/backend.log"

python3 -I "$here/tests/live/verify.py" "$work/out/traces.jsonl" "http://127.0.0.1:$jaeger_port" \
    "$work/quickstart.txt" "$work/frontend.log" "$work/backend.log"
