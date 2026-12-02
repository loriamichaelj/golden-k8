#!/usr/bin/env bash
# Run a golden-k8 playbook against the cluster in build/contract.json.
#
#   scripts/playbook.sh bootstrap [--check-idempotent] [--confirm-existing]
#   scripts/playbook.sh smoke [--confirm-existing]
#   scripts/playbook.sh teardown [--confirm-existing]   (provider existing: make down)
#   scripts/playbook.sh render                          (make render: no cluster needed)
#
# GOLDEN_CONTRACT overrides the outputs contract (default build/contract.json).
# --check-idempotent runs the playbook a second time and fails unless that
# run reports changed=0.
# --confirm-existing is required for anything that touches a provider-existing
# cluster (see the guardrails role).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT/ansible" || exit 1

playbook="${1:?usage: playbook.sh bootstrap|smoke|teardown|render [--check-idempotent] [--confirm-existing]}"
shift
check_idempotent=false confirm_existing=false
for arg in "$@"; do
  case "$arg" in
    --check-idempotent) check_idempotent=true ;;
    --confirm-existing) confirm_existing=true ;;
    *) echo "playbook: unknown option $arg" >&2; exit 2 ;;
  esac
done
[ -f "playbooks/$playbook.yml" ] || { echo "playbook: no such playbook: $playbook" >&2; exit 1; }
contract="${GOLDEN_CONTRACT:-$ROOT/build/contract.json}"
[ -f "$contract" ] || { echo "$playbook: no outputs contract at $contract (run: make infra-up ENV=...)" >&2; exit 1; }
# Pin every tool (kubectl, helm, kubernetes client) to the golden-k8 cluster so
# nothing can fall back to the user's default kubeconfig/current-context.
KUBECONFIG="$(yq -r '.kubeconfig_path' "$contract")"
export KUBECONFIG K8S_AUTH_KUBECONFIG="$KUBECONFIG"
K8S_AUTH_CONTEXT="$(yq -r '.kube_context' "$contract")"
export K8S_AUTH_CONTEXT
# Helm gets its own config, cache and data under build/: the user's Helm repos,
# plugins and registry logins can't leak in.
export HELM_CONFIG_HOME="$ROOT/build/helm/config" HELM_CACHE_HOME="$ROOT/build/helm/cache" HELM_DATA_HOME="$ROOT/build/helm/data"

# Ansible runtime: locked Python env from ansible/pyproject.toml + uv.lock.
uvx_ansible() { uv run --project "$ROOT/ansible" --locked --quiet "$@"; }

# Collections from Galaxy (requirements.yml). An installed version is reused
# without contacting Galaxy, so only a fresh checkout (every CI job) downloads.
# Galaxy now and then fails a request; ansible-galaxy has already stored an
# empty response cache entry for it by then and stops with "Missing expected
# 'results' in ansible-galaxy cache". Retry those failures without the cache.
install_collections() {
  local attempts=4 attempt delay log extra=()
  log="$(mktemp)"
  for attempt in $(seq 1 "$attempts"); do
    if uvx_ansible ansible-galaxy collection install -r requirements.yml -p collections \
        ${extra[@]+"${extra[@]}"} >"$log" 2>&1; then
      rm -f "$log"
      return 0
    fi
    if [ "$attempt" -lt "$attempts" ] && grep -Eqi \
        "Missing expected 'results'|Unknown error when attempting to call Galaxy|Error when finding available api versions|Failed to parse Galaxy response|Failed to download collection|HTTP Error 5[0-9][0-9]|timed out|Connection (reset|refused)|urlopen error|Temporary failure in name resolution|unexpected EOF" \
        "$log"; then
      delay=$((attempt * 10))
      printf 'playbook: ansible-galaxy failed to reach Galaxy (attempt %s/%s), retrying in %ss without its response cache\n' \
        "$attempt" "$attempts" "$delay" >&2
      sleep "$delay"
      extra=(--clear-response-cache)
      continue
    fi
    cat "$log" >&2
    rm -f "$log"
    return 1
  done
}
install_collections

run() {
  uvx_ansible ansible-playbook "playbooks/$playbook.yml" \
    -e "golden_build_dir=$ROOT/build" -e "golden_contract_path=$contract" \
    -e "golden_confirm_existing=$confirm_existing"
}

run
if [ "$check_idempotent" = true ]; then
  echo "$playbook: second run (idempotency check)"
  out="$(run | tee /dev/stderr)"
  recap="$(printf '%s\n' "$out" | grep -E '^localhost +:')"
  if ! printf '%s\n' "$recap" | grep -Eq 'changed=0 .*failed=0'; then
    echo "$playbook: not idempotent: $recap" >&2
    exit 1
  fi
  echo "$playbook: idempotent (changed=0)"
fi
