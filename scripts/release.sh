#!/usr/bin/env bash
# Release helpers. A release is a commit on main whose golden-path workflow
# defaults golden-ref to its own tag, so `@vX.Y.Z` and `@vX` callers run the
# Terraform, Ansible and manifests of the same release.
#
#   scripts/release.sh prepare X.Y.Z   set golden-ref's default to vX.Y.Z and add
#                                      a CHANGELOG section (commit it in a PR)
#   scripts/release.sh check vX.Y.Z    verify a tag is releasable (used by
#                                      .github/workflows/release.yml)
#
# After the prepare PR is merged: git tag vX.Y.Z <merge commit> && git push
# origin vX.Y.Z. The release workflow publishes the release and moves vX.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1
workflow=.github/workflows/golden-path.yml

fail() { printf 'release: %s\n' "$*" >&2; exit 1; }
info() { printf 'release: %s\n' "$*" >&2; }

semver='^[0-9]+\.[0-9]+\.[0-9]+$'
placeholder='- Describe the changes in this release.'

# The body of one CHANGELOG section: section "## v1.2.3" or section "## Unreleased".
section() {
  awk -v head="$1" '
    index($0, head) == 1 && (length($0) == length(head) || substr($0, length(head) + 1, 1) == " ") { inside = 1; next }
    inside && /^## / { exit }
    inside { print }
  ' CHANGELOG.md
}

# The default of the golden-ref input in the reusable workflow.
current_default() {
  yq -r '.on.workflow_call.inputs.golden-ref.default' "$workflow"
}

case "${1:-}" in
  prepare)
    version="${2:-}"
    [[ "$version" =~ $semver ]] || fail "usage: scripts/release.sh prepare X.Y.Z (got '${version}')"
    tag="v$version"
    git rev-parse -q --verify "refs/tags/$tag" >/dev/null && fail "tag $tag already exists"

    # Edit the one line in place (yq would reformat the file).
    line="$(awk '/^      golden-ref:$/ { inside = 1 } inside && /^        default:/ { print NR; exit }' "$workflow")"
    [ -n "$line" ] || fail "golden-ref default not found in $workflow"
    sed -i.bak "${line}s/default: .*/default: $tag/" "$workflow" && rm -f "$workflow.bak"
    [ "$(current_default)" = "$tag" ] || fail "could not set golden-ref's default to $tag"
    info "$workflow: golden-ref defaults to $tag"

    today="$(date -u +%Y-%m-%d)"
    if grep -q "^## $tag " CHANGELOG.md; then
      :
    elif grep -Eq '^## Unreleased[[:space:]]*$' CHANGELOG.md; then
      # What was collected under Unreleased becomes the release's notes.
      awk -v head="## $tag ($today)" '
        !done && /^## Unreleased[[:space:]]*$/ { print head; done = 1; next }
        { print }
      ' CHANGELOG.md > CHANGELOG.md.new && mv CHANGELOG.md.new CHANGELOG.md
      info "CHANGELOG.md: ## Unreleased is now ## $tag ($today); review it"
    else
      awk -v head="## $tag ($today)" -v body="$placeholder" '
        !done && /^## / { print head "\n\n" body "\n"; done = 1 }
        { print }
        END { if (!done) print "\n" head "\n\n" body }
      ' CHANGELOG.md > CHANGELOG.md.new && mv CHANGELOG.md.new CHANGELOG.md
      info "CHANGELOG.md: added a $tag section; describe the release there"
    fi
    info "next: commit in a PR; after merging, tag the merge commit $tag and push the tag"
    ;;

  check)
    tag="${2:-}"
    [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "tag must look like vX.Y.Z (got '$tag')"
    [ "$(current_default)" = "$tag" ] \
      || fail "$workflow defaults golden-ref to $(current_default), not $tag: run scripts/release.sh prepare ${tag#v} first"
    grep -q "^## $tag " CHANGELOG.md || fail "CHANGELOG.md has no '## $tag' section"
    # The section is published as the release notes.
    notes="$(section "## $tag")"
    [ -n "$(printf '%s' "$notes" | tr -d '[:space:]')" ] || fail "CHANGELOG.md: the $tag section is empty"
    if printf '%s\n' "$notes" | grep -Fxq -- "$placeholder"; then
      fail "CHANGELOG.md: the $tag section still has the placeholder '$placeholder'"
    fi
    if [ -n "$(section "## Unreleased" | tr -d '[:space:]')" ]; then
      fail "CHANGELOG.md: ## Unreleased still lists changes; move them into the $tag section"
    fi
    info "ok  $tag: golden-ref default and CHANGELOG match"
    ;;

  *)
    fail "usage: scripts/release.sh prepare X.Y.Z | check vX.Y.Z"
    ;;
esac
