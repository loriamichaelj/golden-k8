#!/usr/bin/env bash
# shellcheck disable=SC2016  # backticks in printf formats are Markdown
# Build the images an environment needs and load them into the local cluster:
# the reference service (spec.app) and every spec.apps component with `build`.
#
#   scripts/image.sh [build/config.json] [--confirm-existing] [--build-only]
#
# --build-only builds and size-checks the images without a cluster (CI runs it
# while the kind cluster is created; the full run then reuses Docker's cache).
# - Reference service: tagged as spec.app.image, built from reference/, and a
#   failure if it is 20 MB or more.
# - Components: tagged as their image, built from build.context (relative to
#   the repository that holds the parameter file; GOLDEN_SOURCE_ROOT overrides
#   it, build/source-root records it) with build.dockerfile.
# - Makes them available to the cluster in build/contract.json. Nothing is ever
#   pushed to a registry:
#     local                    kind load into the golden-k8 kind cluster
#     existing, kind-<name>    kind load into that kind cluster (--confirm-existing)
#     existing, orbstack or    nothing to load: the cluster shares Docker's
#       docker-desktop         image store (--confirm-existing)
# - Writes build/images.json ({image: id}) and, for the reference service,
#   build/image.json ({image, id}). The render step stamps the id on the pod
#   template, so a rebuilt image rolls the Deployment and an unchanged one
#   changes nothing.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/build"
config="${1:-$BUILD/config.json}"
shift || true
confirm="" build_only=false
for arg in "$@"; do
  case "$arg" in
    --confirm-existing) confirm="$arg" ;;
    --build-only) build_only=true ;;
    *) printf 'image: unknown option %s\n' "$arg" >&2; exit 2 ;;
  esac
done
max_mb=20

fail() { printf 'image: %s\n' "$*" >&2; exit 1; }
info() { printf 'image: %s\n' "$*" >&2; }

[ -f "$config" ] || fail "no config at $config (run: make config ENV=...)"

# What to build: "image<TAB>context<TAB>dockerfile<TAB>budget (MB, 0 = none)".
builds=""
if [ "$(yq -r '.spec.app.enabled' "$config")" = true ]; then
  builds="$(printf '%s\t@reference\tDockerfile\t%s\n' "$(yq -r '.spec.app.image' "$config")" "$max_mb")"$'\n'
fi
builds="$builds$(yq -r '.spec.apps[].components[] | select(has("build")) | [.image, .build.context, .build.dockerfile, "0"] | join("\t")' "$config")"
if [ -z "$builds" ]; then
  info "no image to build (spec.app is disabled and no component has build)"
  exit 0
fi

source_root="${GOLDEN_SOURCE_ROOT:-}"
[ -n "$source_root" ] || { [ ! -f "$BUILD/source-root" ] || source_root="$(cat "$BUILD/source-root")"; }
source_root="${source_root:-$ROOT}"

if [ "$build_only" = false ]; then
  [ -f "$BUILD/contract.json" ] || fail "no build/contract.json (run: make infra-up ENV=...)"

  provider="$(yq -r '.spec.provider' "$config")"
  cluster="golden-$(yq -r '.metadata.name' "$config")"
  [ "$(yq -r '.provider' "$BUILD/contract.json")/$(yq -r '.cluster_name' "$BUILD/contract.json")" = "$provider/$cluster" ] \
    || fail "build/contract.json is not for $provider/$cluster (run: make infra-up ENV=...)"
  context="$(yq -r '.kube_context' "$BUILD/contract.json")"
  case "$provider" in
    local) kind_cluster="$(yq -r '.cluster_name' "$BUILD/contract.json")" target="kind \`$kind_cluster\`" ;;
    existing)
      [ "$confirm" = --confirm-existing ] \
        || fail "$context is a cluster golden-k8 did not create: re-run with CONFIRM_EXISTING=yes (make) or --confirm-existing"
      case "$context" in
        kind-*) kind_cluster="${context#kind-}" target="kind \`$kind_cluster\`" ;;
        orbstack | docker-desktop) kind_cluster="" target="\`$context\` (shares Docker's image store)" ;;
        *) fail "no way to hand a local image to context $context: build it with docker and load it into that cluster yourself" ;;
      esac
      ;;
    *) fail "images are only built for clusters on this machine (got provider $provider); golden-k8 never pushes to a registry" ;;
  esac
fi

version="$(git -C "$ROOT" describe --tags --always --dirty 2>/dev/null || echo dev)"
revision="$(git -C "$ROOT" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)"

mkdir -p "$BUILD/summary"
images_json='{}'
rows=''
reference_image='' reference_id=''
while IFS=$'\t' read -r image ctx dockerfile budget; do
  [ -n "$image" ] || continue
  if [ "$ctx" = "@reference" ]; then
    ctx_dir="$ROOT/reference"
    file="$ctx_dir/Dockerfile"
  else
    ctx_dir="$source_root/$ctx"
    file="$ctx_dir/$dockerfile"
    [ -d "$ctx_dir" ] || fail "$image: build context $ctx_dir does not exist (relative to $source_root)"
    [ -f "$file" ] || fail "$image: no $dockerfile in $ctx_dir"
  fi

  info "building $image ($version)"
  # No provenance attestation: it embeds per-build metadata, so every build would
  # get a new digest and roll the Deployment. The image never leaves this machine.
  build_args=()
  if [ "$ctx" = "@reference" ]; then build_args=(--build-arg "VERSION=$version" --build-arg "REVISION=$revision"); fi
  docker build --quiet --provenance=false ${build_args[@]+"${build_args[@]}"} \
    -f "$file" -t "$image" "$ctx_dir" >/dev/null

  id="$(docker image inspect -f '{{.Id}}' "$image")"
  # Uncompressed size = sum of the layers. `docker image inspect .Size` can't be
  # used: the containerd image store counts packed + unpacked content.
  size="$(docker history --human=false --format '{{.Size}}' "$image" | awk '{ s += $1 } END { print s }')"
  size_mb="$(awk -v b="$size" 'BEGIN { printf "%.1f", b / 1000000 }')"
  if [ "$budget" -gt 0 ]; then
    awk -v b="$size" -v max="$budget" 'BEGIN { exit !(b < max * 1000000) }' \
      || fail "$image is $size_mb MB, over the $budget MB budget"
    info "ok  $image is $size_mb MB (< $budget MB)"
    limit="budget $budget MB"
  else
    info "ok  $image is $size_mb MB"
    limit="no budget"
  fi
  [ "$ctx" != "@reference" ] || { reference_image="$image" reference_id="$id"; }
  images_json="$(IMAGE="$image" ID="$id" yq -n -o json -I=0 ". = $images_json | .[strenv(IMAGE)] = strenv(ID)")"
  rows="$rows$(printf '| `%s` | `%s` | %s MB (%s) |\n' "$image" "$version" "$size_mb" "$limit")"$'\n'
done <<< "$builds"
[ "$build_only" = false ] || exit 0

while IFS=$'\t' read -r image _; do
  [ -n "$image" ] || continue
  if [ -n "$kind_cluster" ]; then
    info "loading $image into kind cluster $kind_cluster"
    kind load docker-image "$image" --name "$kind_cluster" >/dev/null
  else
    info "$context shares Docker's image store: nothing to load $image into"
  fi
done <<< "$builds"

printf '%s\n' "$images_json" > "$BUILD/images.json"
if [ -n "$reference_image" ]; then
  printf '{"image": "%s", "id": "%s"}\n' "$reference_image" "$reference_id" > "$BUILD/image.json"
else
  rm -f "$BUILD/image.json"
fi
{
  printf '### Images\n\n| Image | Version | Size | Available to |\n|---|---|---|---|\n'
  printf '%s' "$rows" | sed "s#\$# $target (never pushed) |#"
} > "$BUILD/summary/image.md"
info "$(printf '%s' "$images_json" | yq -r 'length') image(s) → build/images.json"
