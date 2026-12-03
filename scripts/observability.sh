#!/usr/bin/env bash
# Observability checks and access for the environment in build/.
#
#   scripts/observability.sh check   Grafana served via the Gateway with a working
#                                    admin login, every Prometheus target up,
#                                    monitoring memory under the profile budget;
#                                    standard: pod logs in Loki, and a trace sent
#                                    to Alloy's OTLP endpoint found in Tempo
#   scripts/observability.sh login   print the Grafana URL and admin credentials
#
# Every call is pinned to the cluster in build/contract.json.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/build"
action="${1:?usage: observability.sh check|login}"

fail() { printf 'observability: %s\n' "$*" >&2; exit 1; }
info() { printf 'observability: %s\n' "$*" >&2; }

[ -f "$BUILD/contract.json" ] || fail "no build/contract.json (run: make infra-up ENV=...)"
[ -f "$BUILD/config.json" ] || fail "no build/config.json (run: make config ENV=...)"
env_id="$(yq -r '.spec.provider' "$BUILD/config.json")/golden-$(yq -r '.metadata.name' "$BUILD/config.json")"
[ "$(yq -r '.provider' "$BUILD/contract.json")/$(yq -r '.cluster_name' "$BUILD/contract.json")" = "$env_id" ] \
  || fail "build/contract.json is not for $env_id (run: make infra-up ENV=...)"

kc() {
  kubectl --kubeconfig "$(yq -r '.kubeconfig_path' "$BUILD/contract.json")" \
    --context "$(yq -r '.kube_context' "$BUILD/contract.json")" "$@"
}

profile="$(yq -r '.spec.observability.profile' "$BUILD/config.json")"
exposed="$(yq -r '.spec.observability.expose.enabled' "$BUILD/config.json")"
host="$(yq -r '.spec.observability.expose.host' "$BUILD/config.json")"
provider="$(yq -r '.provider' "$BUILD/contract.json")"
# On kind the Gateway listens on 127.0.0.1:<hostHttpPort>.
port="$(yq -r '.spec.cluster.providerOverrides.hostHttpPort // 80' "$BUILD/config.json")"
url="http://$host$([ "$port" = 80 ] || printf ':%s' "$port")"

apps_rendered="$BUILD/rendered/apps.yaml"

admin_secret() { kc -n monitoring get secret grafana-admin -o "jsonpath={.data.$1}" | base64 -d; }

# Grafana through the shared Gateway. Credentials go through curl's config on
# stdin, so they never appear in the process list or in logs.
grafana() { # <path> [auth] → HTTP status
  local path="$1" auth="${2:-}"
  {
    [ -z "$auth" ] || printf 'user = "%s:%s"\n' "$(admin_secret admin-user)" "$(admin_secret admin-password)"
  } | curl -s -o /dev/null -w '%{http_code}' -K - --max-time 5 \
        -H "Host: $host" "http://127.0.0.1:$port$path" || true
}
grafana_json() { # <path> → body, as the admin
  printf 'user = "%s:%s"\n' "$(admin_secret admin-user)" "$(admin_secret admin-password)" \
    | curl -fsS -K - --max-time 5 -H "Host: $host" "http://127.0.0.1:$port$1"
}

# PromQL through the API server proxy (no port-forward, nothing exposed).
promql() { # <query> → JSON result vector
  kc get --raw "/api/v1/namespaces/monitoring/services/http:prometheus-operated:9090/proxy/api/v1/query?query=$(Q="$1" yq -n 'strenv(Q) | @uri')" \
    | yq -p json -o json '.data.result'
}

# Any monitoring Service over the API server proxy (no port-forward).
svc_get() { # <service:port> <path> → body
  kc get --raw "/api/v1/namespaces/monitoring/services/http:$1/proxy$2"
}

retry() { # <seconds> <description> <command...>: retry every 5s until it succeeds
  local deadline=$((SECONDS + $1)) what="$2"; shift 2
  until "$@"; do
    [ "$SECONDS" -lt "$deadline" ] || fail "timed out: $what"
    sleep 5
  done
}

case "$action" in
  login)
    if [ "$exposed" = true ]; then
      printf 'url:      %s\n' "$url"
    else
      printf 'url:      http://127.0.0.1:3000 (run: kubectl -n monitoring port-forward svc/grafana 3000:80)\n'
    fi
    printf 'user:     %s\npassword: %s\n' "$(admin_secret admin-user)" "$(admin_secret admin-password)"
    ;;

  check)
    case "$provider" in
      local | existing) ;;
      *) fail "check runs against clusters on this machine only (provider: $provider)" ;;
    esac

    if [ "$exposed" = true ]; then
      grafana_healthy() { [ "$(grafana /api/health)" = 200 ]; }
      retry 120 "Grafana /api/health via the Gateway ($host)" grafana_healthy
      [ "$(grafana /api/user)" = 401 ] || fail "Grafana answers /api/user without credentials"
      [ "$(grafana /api/user auth)" = 200 ] || fail "Grafana admin login failed"
      info "ok  Grafana via the Gateway at $url, admin login works"
    fi

    targets_up() {
      local total down
      total="$(promql 'count(up)' | yq '.[0].value[1] // 0')"
      down="$(promql 'up == 0' | yq -r '[.[].metric.job] | unique | join(", ")')"
      [ "$total" -gt 0 ] && [ -z "$down" ] || { info "waiting for targets (up: $total, down: ${down:-none})"; return 1; }
      info "ok  Prometheus: all $total targets up"
    }
    retry 180 "every Prometheus target up" targets_up

    case "$profile" in
      lite) budget_mb=1500 ;;
      *) budget_mb=4000 ;;
    esac
    mem_mb() { # <namespace> → working-set memory in MB
      promql "sum(container_memory_working_set_bytes{metrics_path=\"/metrics/resource\",namespace=\"$1\",container!=\"\"})" \
        | yq -r '.[0].value[1] // "0"' | awk '{ printf "%d\n", $1 / 1000000 }'
    }
    have_memory() { [ "$(mem_mb monitoring)" -gt 0 ]; }
    retry 120 "container memory metrics for namespace monitoring" have_memory
    used="$(mem_mb monitoring)"
    info "    memory: monitoring ${used} MB, envoy-gateway-system $(mem_mb envoy-gateway-system) MB (working set)"
    [ "$used" -lt "$budget_mb" ] || fail "monitoring uses ${used} MB, over the $profile budget of ${budget_mb} MB"
    info "ok  observability memory ${used} MB < ${budget_mb} MB ($profile)"

    # What the applications bring (spec.apps[].observability): every rule group
    # loaded by Prometheus, every dashboard folder in Grafana.
    app_groups="" app_folders=""
    if [ -f "$apps_rendered" ]; then
      app_groups="$(yq e -N 'select(.kind == "PrometheusRule") | .spec.groups[].name' "$apps_rendered" | sort -u | paste -sd ' ' -)"
      app_folders="$(yq e -N 'select(.kind == "ConfigMap" and .metadata.labels.grafana_dashboard == "1") | .metadata.annotations.grafana_folder' "$apps_rendered" | sort -u | paste -sd ' ' -)"
    fi
    if [ -n "$app_groups" ]; then
      rules_loaded() {
        local loaded group
        loaded=" $(kc get --raw "/api/v1/namespaces/monitoring/services/http:prometheus-operated:9090/proxy/api/v1/rules" \
          | yq -p json -r '[.data.groups[].name] | join(" ")') "
        for group in $app_groups; do
          [[ "$loaded" == *" $group "* ]] || { info "waiting for rule group $group in Prometheus"; return 1; }
        done
      }
      retry 120 "the applications' rule groups in Prometheus ($app_groups)" rules_loaded
      info "ok  Prometheus: application rule groups loaded: $app_groups"
    fi
    if [ -n "$app_folders" ] && [ "$exposed" = true ]; then
      folders_present() {
        local titles folder
        titles=" $(grafana_json /api/folders 2>/dev/null | yq -p json -r '[.[].title] | join(" ")') "
        for folder in $app_folders; do
          [[ "$titles" == *" $folder "* ]] || { info "waiting for Grafana folder $folder"; return 1; }
        done
      }
      retry 120 "the applications' dashboard folders in Grafana ($app_folders)" folders_present
      info "ok  Grafana: application dashboard folders: $app_folders"
    fi

    log_namespaces="" trace_id=""
    if [ "$profile" = standard ]; then
      # Logs: Alloy ships every container's output to Loki.
      logs_in_loki() {
        log_namespaces="$(svc_get loki:3100 "/loki/api/v1/label/namespace/values?since=15m" 2>/dev/null \
          | yq -p json -r '.data // [] | join(", ")')"
        [ -n "$log_namespaces" ] && [[ ", $log_namespaces," == *", monitoring,"* ]] \
          || { info "waiting for logs in Loki"; return 1; }
      }
      retry 180 "pod logs in Loki" logs_in_loki
      info "ok  Loki: logs from namespaces $log_namespaces"

      # Traces: one span to Alloy's OTLP/HTTP receiver, read back from Tempo.
      trace_id="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
      now="$(date +%s)000000000"
      span="$(mktemp)"
      printf '{"resourceSpans":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"golden-k8-check"}}]},"scopeSpans":[{"scope":{"name":"golden-k8"},"spans":[{"traceId":"%s","spanId":"%s","name":"observability check","kind":1,"startTimeUnixNano":"%s","endTimeUnixNano":"%s"}]}]}]}' \
        "$trace_id" "$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')" "$now" "$now" > "$span"
      # OTLP/HTTP needs a Content-Type, which the API server proxy (kubectl
      # create --raw) does not send: a port-forward for this one request.
      pf_log="$(mktemp)"
      # kubectl itself in the background (not the kc function's subshell), so
      # that kill stops the port-forward.
      kubectl --kubeconfig "$(yq -r '.kubeconfig_path' "$BUILD/contract.json")" \
        --context "$(yq -r '.kube_context' "$BUILD/contract.json")" \
        -n monitoring port-forward svc/alloy :4318 > "$pf_log" 2>&1 &
      pf=$!
      otlp_port=""
      for _ in $(seq 1 20); do
        otlp_port="$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$pf_log" | head -1)"
        [ -z "$otlp_port" ] || break
        sleep 0.5
      done
      sent=false
      [ -z "$otlp_port" ] || ! curl -fsS --max-time 10 -H 'Content-Type: application/json' --data-binary @"$span" \
        "http://127.0.0.1:$otlp_port/v1/traces" > /dev/null || sent=true
      kill "$pf" 2> /dev/null || true
      wait "$pf" 2> /dev/null || true
      rm -f "$span" "$pf_log"
      [ "$sent" = true ] || fail "could not send an OTLP trace to Alloy (svc/alloy:4318)"
      trace_in_tempo() {
        svc_get tempo:3200 "/api/v2/traces/$trace_id" 2>/dev/null | grep -q 'observability check' \
          || { info "waiting for trace $trace_id in Tempo"; return 1; }
      }
      retry 120 "trace $trace_id in Tempo" trace_in_tempo
      info "ok  Tempo: trace $trace_id sent to Alloy (OTLP) and found"
    fi

    mkdir -p "$BUILD/summary"
    {
      printf '### Observability (%s)\n\n| Check | Result |\n|---|---|\n' "$profile"
      [ "$exposed" != true ] || printf '| Grafana through the Gateway | ✅ %s, admin login works |\n' "$url"
      printf '| Prometheus targets | ✅ all %s up |\n' "$(promql 'count(up)' | yq '.[0].value[1]')"
      [ -z "$app_groups" ] || printf '| Application rule groups in Prometheus | ✅ %s |\n' "$app_groups"
      [ -z "$app_folders" ] || [ "$exposed" != true ] || printf '| Application dashboard folders in Grafana | ✅ %s |\n' "$app_folders"
      [ -z "$log_namespaces" ] || printf '| Logs in Loki | ✅ namespaces %s |\n' "$log_namespaces"
      [ -z "$trace_id" ] || printf '| Trace through Alloy into Tempo | ✅ %s |\n' "$trace_id"
      printf '| Memory, monitoring namespace | ✅ %s MB (budget %s MB) |\n' "$used" "$budget_mb"
      printf '| Memory, envoy-gateway-system | %s MB |\n' "$(mem_mb envoy-gateway-system)"
    } > "$BUILD/summary/observability.md"
    ;;

  *) fail "unknown action: $action (check|login)" ;;
esac
