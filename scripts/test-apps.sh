#!/usr/bin/env bash
# shellcheck disable=SC2016  # $p, $found in the yq expressions are yq variables
# Application tests: every architecture example (examples/architectures) and
# every tests/apps fixture is normalized and rendered without a cluster, then
# the rendered manifests are checked for what every application must get.
#
#   scripts/test-apps.sh
#
# tests/apps/invalid/*.yaml must fail to render, with the text on the file's
# first line ("# expect: <substring>") in the output. Renders into build/, so
# never run it next to another make target.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1

pass=0; fail=0
ok()  { pass=$((pass + 1)); printf '  \033[32mok\033[0m    %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  \033[31mFAIL\033[0m  %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; }

# check <name> <yq expression, printing offenders> [rendered file]
check() {
  local out
  out="$(yq ea -N "$2" "build/rendered/${3:-apps.yaml}" 2>&1)"
  if [ -z "$out" ]; then ok "$1"; else bad "$1" "$out"; fi
}

# expect_count <name> <count> <yq condition>: documents of apps.yaml matching it
# (evaluated one document at a time; collecting them with eval-all and [.]
# miscounts in some yq versions).
expect_count() {
  local n
  n="$(yq e -N "select($3) | .metadata.name" build/rendered/apps.yaml 2>&1 | grep -c .)"
  if [ "$n" = "$2" ]; then ok "$1"; else bad "$1" "expected $2, found $n"; fi
}

render() { # <environment file>: config + render, output in $out
  # Each file's own observability profile, in CI too (it decides what renders).
  out="$(GOLDEN_CI_PROFILE="$(yq -r '.spec.observability.profile // "lite"' "$1")" \
    scripts/config.sh "$1" build/config.json 2>&1 && scripts/render.sh build/config.json 2>&1)"
}

echo "valid:"
for f in examples/architectures/environments/*.yaml tests/apps/valid/*.yaml; do
  if ! render "$f"; then bad "$f renders" "$out"; continue; fi
  ok "$f renders and passes kubeconform"

  # Every pod is non-root, drops capabilities and mounts no service account token.
  for spec in 'select(.kind == "Deployment" or .kind == "StatefulSet") | .spec.template.spec' \
              'select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec'; do
    check "$f: pods run non-root without a token" "$spec
      | select(.securityContext.runAsNonRoot != true or .automountServiceAccountToken != false)
      | \"a pod of \" + .containers[0].name + \" can run as root or mounts a token\""
    check "$f: containers drop capabilities and escalation" "$spec | .containers[]
      | select(.securityContext.allowPrivilegeEscalation != false or .securityContext.capabilities.drop[0] != \"ALL\")
      | \"container \" + .name + \" keeps privileges\""
  done
  # Nothing is published except through the Gateway.
  check "$f: only ClusterIP Services" 'select(.kind == "Service" and .spec.type != "ClusterIP") | .metadata.name'
  # Metrics scraped on a service's own port are never published by its route.
  check "$f: routes hide metrics on the service port" '. as $d ireduce ([]; . + [$d]) | . as $docs
    | .[] | select(.kind == "ServiceMonitor" and .spec.endpoints[0].port == "http") | . as $sm
    | $docs[] | select(.kind == "HTTPRoute" and .metadata.name == $sm.metadata.name and .metadata.namespace == $sm.metadata.namespace)
    | select([.spec.rules[] | select(.filters[]?.type == "ExtensionRef")] | length == 0)
    | "route " + .metadata.namespace + "/" + .metadata.name + " publishes " + $sm.spec.endpoints[0].path'
  # Backing services run digest-pinned images (k8s/workloads/images/<type>/Dockerfile).
  check "$f: backing images pinned by digest" 'select(.kind == "StatefulSet") | .spec.template.spec.containers[].image
    | select(test("@sha256:[a-f0-9]{64}$") | not)'
  # Workers with health are probed on health.port.
  while IFS=/ read -r app worker port; do
    [ -n "$worker" ] || continue
    check "$f: worker $app/$worker is probed on $port" \
      "select(.kind == \"Deployment\" and .metadata.namespace == \"$app\" and .metadata.name == \"$worker\")
       | .spec.template.spec.containers[0]
       | select(.readinessProbe.httpGet.port != $port or .livenessProbe.httpGet.port != $port or .startupProbe.httpGet.port != $port)
       | \"probes: \" + (.readinessProbe | tostring)"
  done < <(yq -r '.spec.apps[] | .name as $a | .components[] | select(.type == "worker" and has("health")) | $a + "/" + .name + "/" + (.health.port | tostring)' build/config.json)
  # Dashboards and rules an application brings (spec.apps[].observability).
  expect_count "$f: dashboards load in Grafana, in their application's folder" \
    "$(yq '[.spec.apps[].observability.dashboards[]] | length' build/config.json)" \
    '.kind == "ConfigMap" and .metadata.labels.grafana_dashboard == "1" and .metadata.annotations.grafana_folder == .metadata.namespace'
  expect_count "$f: rules files become PrometheusRules with groups" \
    "$(yq '[.spec.apps[].observability.rules[]] | length' build/config.json)" \
    '.kind == "PrometheusRule" and (.spec.groups | length) > 0'
  # standard profile: every workload can send traces to Alloy.
  if [ "$(yq -r '.spec.observability.profile' build/config.json)" = standard ]; then
    for spec in 'select(.kind == "Deployment") | .spec.template.spec' \
                'select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec'; do
      check "$f: workloads get the OTLP endpoint (standard)" "$spec
        | select([.containers[0].env[] | select(.name == \"OTEL_EXPORTER_OTLP_ENDPOINT\")] | length == 0)
        | .containers[0].name"
    done
    for app in $(yq -r '.spec.apps[].name' build/config.json); do
      expect_count "$f: $app may reach Alloy's OTLP ports (standard)" 1 \
        ".kind == \"NetworkPolicy\" and .metadata.namespace == \"$app\" and .metadata.name == \"otlp-to-alloy\""
    done
  fi
  # Every application namespace exists with the tenant controls.
  for app in $(yq -r '.spec.apps[].name' build/config.json); do
    # Network policies only ever name pods of their own application.
    check "$f: policies of $app stay inside it" \
      "select(.kind == \"NetworkPolicy\" and .metadata.namespace == \"$app\")
       | [.spec.egress[].to[].podSelector.matchLabels.\"app.kubernetes.io/instance\", .spec.ingress[].from[].podSelector.matchLabels.\"app.kubernetes.io/instance\"]
       | map(select(. != null and . != \"$app\")) | select(length > 0)
       | \"a policy in $app names pods of \" + join(\",\")"
    check "$f: namespace $app exists and is restricted" \
      "[.] | map(select(.kind == \"Namespace\" and .metadata.name == \"$app\" and .metadata.labels.\"pod-security.kubernetes.io/enforce\" == \"restricted\"))
       | select(length != 1) | \"namespace $app: \" + (length | tostring) + \" restricted match(es)\"" platform/namespaces.yaml
    quota="$(yq -r ".spec.apps[] | select(.name == \"$app\") | .quota" build/config.json)"
    check "$f: namespace $app gets the $quota quota" \
      "select(.kind == \"ResourceQuota\" and .metadata.namespace == \"$app\" and .metadata.labels.\"golden-k8/quota\" != \"$quota\")
       | .metadata.labels.\"golden-k8/quota\"" platform/namespaces.yaml
    check "$f: namespace $app has quota and default-deny" \
      "[.] | map(select(.metadata.namespace == \"$app\" and (.metadata.name == \"golden-quota\" or .metadata.name == \"default-deny-all\")) | .metadata.name)
       | select(length != 2) | \"$app has only: \" + join(\",\")" platform/namespaces.yaml
  done
done

# Cloud providers spread over zones; nothing is loaded from a local image store.
if render tests/apps/valid/aws-registry-images.yaml; then
  check "aws: replicas spread over zones" '
    select(.kind == "Deployment") | .spec.template.spec
    | select((.topologySpreadConstraints | map(.topologyKey) | contains(["topology.kubernetes.io/zone"])) != true)
    | "deployment " + .containers[0].name + " has no zone spread"'
  check "aws: no local-only image pull policy" '
    select(.kind == "Deployment") | .spec.template.spec.containers[] | select(has("imagePullPolicy")) | .name'
else
  bad "tests/apps/valid/aws-registry-images.yaml renders" "$out"
fi

echo "invalid:"
for f in tests/apps/invalid/*.yaml; do
  expect="$(sed -n '1s/^# expect: //p' "$f")"
  if [ -z "$expect" ]; then bad "$f" "missing '# expect: …' on line 1"; continue; fi
  if render "$f"; then
    bad "$f" "expected failure, but it rendered"
  elif printf '%s' "$out" | grep -Fq -- "$expect"; then
    ok "$f"
  else
    bad "$f" "failed, but not with: $expect"$'\n'"$out"
  fi
done

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
