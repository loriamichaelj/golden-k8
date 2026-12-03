#!/usr/bin/env bash
# shellcheck disable=SC2016  # backticks in printf formats are Markdown
# Misconfiguration scans of the infrastructure and app manifests.
#
#   scripts/security-scan.sh
#
# Trivy gates: any HIGH or CRITICAL finding fails the scan (accepted findings,
# each with a reason, are in .trivyignore). Checkov reports only: without its
# paid API its findings carry no severity, so they inform rather than gate.
# Both write SARIF for GitHub code scanning to build/security/, and a Markdown
# summary goes to build/summary/security.md.
#
# Scope: terraform/modules (every provider's network and cluster settings,
# including the registry modules they wrap), k8s/reference, and the spec.apps
# manifests k8s/workloads/apps.yaml.j2 renders for every component type (the
# combined architecture example and a cloud fixture, rendered into
# build/security-apps; summary and gate only, no SARIF upload: the files are
# not in the repository). The stacks only feed the parameter file into those
# modules; scanners can't evaluate values that come from a file at runtime, so
# scanning the stacks gives false positives.
#
# Nothing is sent to the scanners' vendors: telemetry and version checks are
# off. Trivy still downloads its public check bundle into build/trivy-cache.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1
out="$ROOT/build/security"
rm -rf "$out"
mkdir -p "$out" "$ROOT/build/summary"

targets=(terraform/modules k8s/reference build/security-apps)

# Render the applications (build/config.json is restored afterwards, so the
# environment in build/ stays the one make config last chose).
apps_dir="$ROOT/build/security-apps"
rm -rf "$apps_dir"
mkdir -p "$apps_dir"
saved_config=""
if [ -f "$ROOT/build/config.json" ]; then
  saved_config="$(mktemp)"
  cp "$ROOT/build/config.json" "$saved_config"
  [ ! -f "$ROOT/build/source-root" ] || cp "$ROOT/build/source-root" "$saved_config.source-root"
fi
# shellcheck disable=SC2329  # called by the EXIT trap
restore_config() {
  [ -n "$saved_config" ] || return 0
  mv "$saved_config" "$ROOT/build/config.json"
  [ ! -f "$saved_config.source-root" ] || mv "$saved_config.source-root" "$ROOT/build/source-root"
}
trap restore_config EXIT
for env in examples/architectures/environments/combined.yaml tests/apps/valid/aws-registry-images.yaml; do
  scripts/config.sh "$env" "$ROOT/build/config.json" 2>/dev/null
  scripts/render.sh "$ROOT/build/config.json" >/dev/null
  cp "$ROOT/build/rendered/apps.yaml" "$apps_dir/$(basename "$env")"
done

trivy_args=(config --disable-telemetry --skip-version-check --quiet
  --cache-dir "$ROOT/build/trivy-cache" --skip-dirs '**/.terraform' --ignorefile "$ROOT/.trivyignore")

# Checkov: no guideline lookups or downloads from its vendor.
export BC_SKIP_MAPPING=TRUE CHECKOV_RUN_SCA_PACKAGE_SCAN_V2=false

status=0
rows=""
for target in "${targets[@]}"; do
  name="$(basename "$target")"

  # Trivy: SARIF with every severity for the Security tab, then the gate.
  trivy "${trivy_args[@]}" --format sarif --output "$out/trivy-$name.sarif" "$target"
  if ! trivy "${trivy_args[@]}" --severity HIGH,CRITICAL --exit-code 1 "$target"; then
    status=1
  fi

  # Checkov, report only.
  case "$target" in
    terraform/*) framework=terraform ;;
    *) framework=kubernetes ;;
  esac
  checkov --directory "$target" --framework "$framework" --quiet --compact --soft-fail \
    --skip-download --skip-path '\.terraform' \
    --output cli --output sarif --output-file-path "console,$out/checkov-$name.sarif" >/dev/null

  # Code scanning needs repository-relative paths: Trivy writes them relative
  # to the target, Checkov repeats the target. Registry module paths
  # (terraform-aws-modules/...) aren't in the repository and stay as they are.
  for sarif in "$out/trivy-$name.sarif" "$out/checkov-$name.sarif"; do
    T="$target" yq -i -p json -o json '
      (.runs[].results[].locations[].physicalLocation.artifactLocation.uri) |= (
        sub("^" + strenv(T) + "/" + strenv(T) + "/"; strenv(T) + "/")
        | (if test("^(terraform|k8s)/|^terraform-aws-modules/") then . else strenv(T) + "/" + . end)
      )' "$sarif"
  done

  count() { # <sarif> <level...> → number of results at those levels
    local file="$1"; shift
    local levels; levels="$(printf '"%s",' "$@")"
    yq -p json -o yaml ".runs[].results[] | select(.level as \$l | [${levels%,}] | contains([\$l]))" "$file" 2>/dev/null \
      | grep -c '^ruleId:' || true
  }
  t_high="$(count "$out/trivy-$name.sarif" error)"
  t_other="$(count "$out/trivy-$name.sarif" warning note)"
  c_all="$(count "$out/checkov-$name.sarif" error warning note)"
  mark="✅"; [ "$t_high" -eq 0 ] || mark="❌"
  label="\`$target\`"
  [ "$target" != build/security-apps ] || label="\`spec.apps\` (rendered examples)"
  rows+="| $label | $mark $t_high | $t_other | $c_all |"$'\n'
done

{
  printf '### Security scan\n\n'
  printf 'Trivy gates on HIGH/CRITICAL (accepted findings with reasons in `.trivyignore`). Checkov reports only. Full results: Security tab (code scanning).\n\n'
  printf '| Target | Trivy high/critical | Trivy medium/low | Checkov failed checks |\n|---|---:|---:|---:|\n'
  printf '%s' "$rows"
} > "$ROOT/build/summary/security.md"

cat "$ROOT/build/summary/security.md"
exit "$status"
