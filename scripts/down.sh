#!/usr/bin/env bash
# Tear down an environment (make down).
#
#   scripts/down.sh [build/config.json] [--confirm-existing]
#
# provider local:    destroy the kind cluster.
# provider existing: remove only what golden-k8 installed (Gateway, Helm
#                    releases, namespaces labelled golden-k8/managed=true),
#                    then forget the Terraform state. The cluster stays.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
config="${1:-$ROOT/build/config.json}"
shift || true

info() { printf 'down: %s\n' "$*" >&2; }

provider="$(yq -r '.spec.provider' "$config")"
if [ "$provider" = existing ]; then
  name="$(yq -r '.metadata.name' "$config")"
  contract="$ROOT/build/contract.json"
  if [ "$(yq -r '.spec.pipeline.apply' "$config")" != true ]; then
    info "spec.pipeline.apply is false for existing/$name: golden-k8 never installed anything, nothing to remove"
  else
    # Teardown needs this environment's contract. When it is missing (make
    # clean, another environment's infra-down) or belongs to another
    # environment, recreate it: a kubeconfig snapshot only, no cluster contacted.
    if [ ! -f "$contract" ] || [ "$(yq -r '.provider + "/" + .cluster_name' "$contract")" != "existing/golden-$name" ]; then
      info "no outputs contract for existing/golden-$name in build/: recreating it"
      "$ROOT/scripts/infra.sh" up "$config"
    fi
    "$ROOT/scripts/playbook.sh" teardown "$@"
  fi
fi
"$ROOT/scripts/infra.sh" down "$config"
