#!/usr/bin/env bash
# Normalize an environment file into a validated config.
#
#   scripts/config.sh <environment.yaml> [output.json]
#
# 1. Validate the environment file against schema/golden.schema.json
# 2. Deep-merge defaults: _common → _cloud (aws/gcp/azure) → <provider> → environment,
#    then per-type component defaults (schema/defaults/components.yaml) for spec.apps
# 3. Validate the result against schema/config.schema.json
# 4. Semantic checks JSON Schema can't express
# 5. CI only: force the lite observability profile (warns when overriding)
# Output defaults to build/config.json.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCHEMA_DIR="$ROOT/schema"
DEFAULTS_DIR="$SCHEMA_DIR/defaults"

env_file="${1:?usage: config.sh <environment.yaml> [output.json]}"
out_file="${2:-$ROOT/build/config.json}"

fail() { printf 'config: %s\n' "$*" >&2; exit 1; }
warn() {
  printf 'config: warning: %s\n' "$*" >&2
  # GitHub Actions annotation (workflow commands are read from stdout)
  if [ "${GITHUB_ACTIONS:-}" = "true" ]; then printf '::warning file=%s::%s\n' "$env_file" "$*"; fi
}

[ -f "$env_file" ] || fail "no such file: $env_file"

# 1. Input schema (errors point at the user's own file)
validate() { # <schema> <instance> <message>: print validator output only on failure
  local out
  out="$(check-jsonschema --color never --schemafile "$1" "$2" 2>&1)" || { printf '%s\n' "$out" >&2; fail "$3"; }
}
validate "$SCHEMA_DIR/golden.schema.json" "$env_file" "$env_file does not match schema/golden.schema.json"

# 2. Layered defaults
provider="$(yq -r '.spec.provider' "$env_file")"
layers=("$DEFAULTS_DIR/_common.yaml")
case "$provider" in
  aws|gcp|azure) layers+=("$DEFAULTS_DIR/_cloud.yaml") ;;
esac
layers+=("$DEFAULTS_DIR/$provider.yaml" "$env_file")

mkdir -p "$(dirname "$out_file")"
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
# Maps merge deeply; arrays (e.g. nodePools) are replaced, not appended.
# shellcheck disable=SC2016  # $doc is a yq variable, not a shell one
yq eval-all -o json '. as $doc ireduce ({}; . * $doc) | sort_keys(..)' "${layers[@]}" > "$tmp"

# Components (spec.apps[].components[]) are list entries, so the layers above
# cannot default them: apply the per-type defaults and derived values here.
# shellcheck disable=SC2016  # $d and $app are yq variables, not shell ones
COMPONENT_DEFAULTS="$DEFAULTS_DIR/components.yaml" yq -i -o json '
  (load(strenv(COMPONENT_DEFAULTS))) as $d
  | .spec.apps[] |= ({"quota": "standard", "secrets": [], "observability": {"dashboards": [], "rules": []}} * .)
  | .spec.apps[].secrets[] |= ({"length": 32} * .)
  | .spec.apps[].components[] |= (($d[.type] // {}) * .)
  | (.spec.apps[].components[] | select(.type == "worker" and has("health")) | .health)
      |= ({"readiness": "/"} * .) | (.spec.apps[].components[] | select(.type == "worker" and has("health")) | .health)
      |= ({"liveness": .readiness} * .)
  | (.spec.apps[].components[] | select(has("expose")) | .expose) |= ({"path": "/", "stripPrefix": false} * .)
  | (.spec.apps[].components[] | select(has("expose")) | .expose) |= (. * {"smokePath": (.smokePath // .path)})
  | (.spec.apps[].components[] | select(has("build")) | .build) |= ({"dockerfile": "Dockerfile"} * .)
  | .spec.apps[] |= (.name as $app | .components[] |= (
      with(select(has("build") and (has("image") | not));
        .image = "golden-local/" + $app + "-" + .name + ":dev")))
' "$tmp"

# 3. Normalized schema (every defaulted field present)
validate "$SCHEMA_DIR/config.schema.json" "$tmp" "merged config for $env_file does not match schema/config.schema.json (check schema/defaults/)"

# 4. Semantic checks
# shellcheck disable=SC2016  # $provider, $a, $c, ... are yq variables, not shell ones
errors="$(yq -r '
  .spec.provider as $provider
  | (.spec.app.enabled and .spec.app.expose.enabled) as $refOn
  | .spec.app.expose.host as $refHost
  | .spec.observability.expose.enabled as $grafanaOn
  | .spec.observability.expose.host as $grafanaHost
  | [
    (.spec.cluster.nodePools // [] | .[] | select(.min > .max)
      | "spec.cluster.nodePools[" + .name + "]: min (" + (.min|tostring) + ") must be <= max (" + (.max|tostring) + ")"),
    (.spec.cluster.nodePools // [] | group_by(.name) | .[] | select(length > 1)
      | "spec.cluster.nodePools: duplicate pool name \"" + .[0].name + "\""),

    # spec.apps: names and references. (In yq a pipe into an expression that
    # only uses variables still runs after select() found nothing, so every
    # message below includes a path relative to the selected node.)
    (.spec.apps // [] | group_by(.name) | .[] | select(length > 1)
      | "spec.apps: duplicate application name \"" + .[0].name + "\""),
    (.spec.apps // [] | .[]
      | select(.name | test("^(default|monitoring|envoy-gateway-system|reference|local-path-storage|kube-.*)$"))
      | "spec.apps[" + .name + "]: the name is a namespace the cluster or golden-k8 already uses"),
    (.spec.apps // [] | .[] | . as $a | .components | group_by(.name) | .[] | select(length > 1)
      | "spec.apps[" + $a.name + "]: duplicate component name \"" + .[0].name + "\""),
    (.spec.apps // [] | .[] | . as $a | .components[] | . as $c | (.uses // [])[]
      | . as $u
      | ($a.components | map(select(.name == $u)) | .[0]) as $t
      | (if $u == $c.name then "uses itself"
         elif $t == null then "is not a component of this application"
         elif ($t.type == "worker" or $t.type == "cronjob") then "is a " + $t.type + ", which has no Service to connect to"
         else "" end) as $why
      | select($why != "")
      | "spec.apps[" + $a.name + "].components[" + $c.name + "].uses: \"" + . + "\" " + $why),

    # spec.apps: generated secrets
    (.spec.apps // [] | .[] | . as $a | (.secrets // []) | group_by(.name) | .[] | select(length > 1)
      | "spec.apps[" + $a.name + "].secrets: duplicate secret name \"" + .[0].name + "\""),
    (.spec.apps // [] | .[] | . as $a | (.secrets // [])[] | select(.name | test("-credentials$"))
      | "spec.apps[" + $a.name + "].secrets[" + .name + "]: names ending in -credentials belong to postgres and redis components"),

    # spec.apps: observability files become resources named after the file
    (.spec.apps // [] | .[] | . as $a
      | [.observability.dashboards[] | split("/") | .[-1] | sub("\\.json$"; "") | downcase | sub("[^a-z0-9-]+"; "-")]
      | group_by(.) | .[] | select(length > 1)
      | "spec.apps[" + $a.name + "].observability.dashboards: two files named " + .[0] + " (file names must differ)"),
    (.spec.apps // [] | .[] | . as $a
      | [.observability.rules[] | split("/") | .[-1] | sub("\\.ya?ml$"; "") | downcase | sub("[^a-z0-9-]+"; "-")]
      | group_by(.) | .[] | select(length > 1)
      | "spec.apps[" + $a.name + "].observability.rules: two files named " + .[0] + " (file names must differ)"),

    # spec.apps: exposure, builds, scaling
    ([.spec.apps // [] | .[] | .components[] | select(has("expose")) | .expose.host + .expose.path]
      | group_by(.) | .[] | select(length > 1)
      | "spec.apps: " + .[0] + " is exposed by more than one component"),
    (.spec.apps // [] | .[] | . as $a | .components[] | select(has("expose"))
      | select(($refOn and .expose.host == $refHost) or ($grafanaOn and .expose.host == $grafanaHost))
      | "spec.apps[" + $a.name + "].components[" + .name + "].expose.host: " + .expose.host + " is already used by the reference service or Grafana"),
    (.spec.apps // [] | .[] | . as $a | .components[] | select(has("build"))
      | select($provider == "aws" or $provider == "gcp" or $provider == "azure")
      | "spec.apps[" + $a.name + "].components[" + .name + "].build: images are built only for local and existing clusters; push the image and set image"),
    (.spec.apps // [] | .[] | . as $a | .components[] | select(has("build"))
      | select((.build.context | test("(^|/)\\.\\.(/|$)")) or (.build.dockerfile | test("(^|/)\\.\\.(/|$)")))
      | "spec.apps[" + $a.name + "].components[" + .name + "].build: paths must stay inside the repository (no ..)"),
    (.spec.apps // [] | .[] | . as $a | .components[] | select(.type == "service" and .autoscaling.enabled and .autoscaling.maxReplicas < .replicas)
      | "spec.apps[" + $a.name + "].components[" + .name + "].autoscaling.maxReplicas: must be >= replicas")
  ] | .[]
' "$tmp")"

# Files an application brings (spec.apps[].observability) are relative to the
# repository that holds the parameter file (the directory itself outside git),
# like build contexts: they must exist there and parse.
env_dir="$(cd "$(dirname "$env_file")" && pwd)"
source_root="$(git -C "$env_dir" rev-parse --show-toplevel 2>/dev/null || printf '%s' "$env_dir")"
# shellcheck disable=SC2016  # $a is a yq variable
while IFS=$'\t' read -r app kind path; do
  [ -n "$path" ] || continue
  where="spec.apps[$app].observability.$kind: $path"
  f="$source_root/$path"
  if [[ "/$path/" == */../* ]]; then
    errors+=$'\n'"$where: paths must stay inside the repository (no ..)"
  elif [ ! -f "$f" ]; then
    errors+=$'\n'"$where: no such file in $source_root"
  elif [ "$kind" = dashboards ]; then
    if [ "$(wc -c < "$f")" -gt 900000 ]; then
      errors+=$'\n'"$where: over 900 kB (a ConfigMap holds at most 1 MiB)"
    elif ! yq -p json -e 'type == "!!map"' "$f" > /dev/null 2>&1; then
      errors+=$'\n'"$where: not a JSON object (a Grafana dashboard)"
    fi
  elif ! yq -e '(.groups // .spec.groups) | type == "!!seq" and length > 0' "$f" > /dev/null 2>&1; then
    errors+=$'\n'"$where: no rule groups (a rules file's groups:, or a PrometheusRule's spec.groups)"
  fi
done < <(yq -r '.spec.apps[] | .name as $a
  | ((.observability.dashboards[] | [$a, "dashboards", .] | @tsv),
     (.observability.rules[] | [$a, "rules", .] | @tsv))' "$tmp")
errors="${errors#$'\n'}"

if [ -n "$errors" ]; then
  printf '%s\n' "$errors" | sed 's/^/  /' >&2
  fail "$env_file failed semantic checks"
fi

# Allowed, but worth saying: the shared Gateway only serves plain HTTP, and on
# the clouds its load balancer is public unless lbAnnotations make it internal.
case "$provider" in
  aws|gcp|azure)
    if [ "$(yq -r '.spec.observability.expose.enabled' "$tmp")" = true ]; then
      warn "spec.observability.expose: Grafana is published on the shared Gateway, which serves plain HTTP: its admin login would cross the network unencrypted. Make the load balancer internal (spec.cluster.providerOverrides.lbAnnotations) or put TLS in front of it."
    fi
    ;;
esac

# 5. CI runs the profile GOLDEN_CI_PROFILE names (lite unless the workflow's
#    ci-profile input says standard), whatever the parameter file says: a
#    runner's memory, not the environment, decides what fits.
profile="$(yq -r '.spec.observability.profile' "$tmp")"
if [ "${CI:-}" = "true" ]; then
  ci_profile="${GOLDEN_CI_PROFILE:-lite}"
  case "$ci_profile" in
    lite | standard) ;;
    *) fail "GOLDEN_CI_PROFILE (the ci-profile input) must be lite or standard, not '$ci_profile'" ;;
  esac
  if [ "$profile" != "$ci_profile" ]; then
    warn "spec.observability.profile '$profile' is ignored in CI: using $ci_profile (input ci-profile)"
    P="$ci_profile" yq -i -o json '.spec.observability.profile = strenv(P)' "$tmp"
  fi
fi

mv "$tmp" "$out_file"
trap - EXIT
# Where spec.apps[].components[].build.context and the observability files are
# relative to (see above).
printf '%s\n' "$source_root" > "$(dirname "$out_file")/source-root"
printf 'config: %s → %s (%s)\n' "$env_file" "${out_file#"$ROOT"/}" "$provider" >&2
