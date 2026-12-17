#!/usr/bin/env bash
# Local end-to-end test for .github/scripts/sync_upstream_release.sh using
# throwaway bare repositories and a stubbed gh. Nothing here touches GitHub.
#
# The fork owns README.md, the manifest fields that the script sets, and the
# workflow files, so an upstream release that edits the same lines must still
# sync. Any other conflict must stop the sync before it pushes.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$SCRIPT_DIR/sync_upstream_release.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/sync-upstream-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

STATE="$TMP/state"
BIN="$TMP/bin"
mkdir -p "$STATE" "$BIN" "$TMP/upstream-src"
: >"$STATE/releases.log"

# --- stub gh ---------------------------------------------------------------
cat >"$BIN/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  api)
    cat "$STATE/release.json"
    ;;
  release)
    case "${2:-}" in
      view)
        tag=$3
        if grep -qx "$tag" "$STATE/releases.log" 2>/dev/null; then
          echo "release $tag"
          exit 0
        fi
        exit 1
        ;;
      create)
        tag=$3
        printf '%s\n' "$tag" >>"$STATE/releases.log"
        ;;
      *)
        echo "unexpected gh release command: $*" >&2
        exit 1
        ;;
    esac
    ;;
  *)
    echo "unexpected gh command: $*" >&2
    exit 1
    ;;
esac
STUB
chmod +x "$BIN/gh"

release_json() {
  local tag=$1
  jq -n --arg tag "$tag" '{
    tag_name: $tag,
    body: ("Upstream notes for " + $tag),
    prerelease: false
  }' >"$STATE/release.json"
}

manifest() {
  jq --indent 2 --arg v "$1" --arg d "$2" \
    '.version = $v | .documentation = $d' \
    "$TMP/upstream-src/custom_components/gree_custom/manifest.json" >"$TMP/m" &&
    mv "$TMP/m" "$TMP/upstream-src/custom_components/gree_custom/manifest.json"
}

# --- upstream 5.0.4, then a fork clone -------------------------------------
git -C "$TMP/upstream-src" init -q -b master
mkdir -p "$TMP/upstream-src/custom_components/gree_custom"
cat >"$TMP/upstream-src/README.md" <<'EOF'
# Upstream title

Upstream text.
EOF
printf '{\n  "domain": "gree_custom",\n  "version": "5.0.4",\n  "documentation": "https://github.com/upstream/repo"\n}\n' \
  >"$TMP/upstream-src/custom_components/gree_custom/manifest.json"
printf 'frame 5.0.4\n' >"$TMP/upstream-src/code.txt"
mkdir -p "$TMP/upstream-src/docs"
cat >"$TMP/upstream-src/docs/architecture.md" <<'EOF'
# Architecture

## Recovery

When a poll fails, the coordinator tries again.
EOF
git -C "$TMP/upstream-src" add .
git -C "$TMP/upstream-src" -c user.name=upstream -c user.email=upstream@example.com \
  commit -qm 'Release 5.0.4'
git -C "$TMP/upstream-src" -c user.name=upstream -c user.email=upstream@example.com \
  tag -a 5.0.4 -m 'Release 5.0.4'

git clone -q --bare "$TMP/upstream-src" "$TMP/upstream.git"
git clone -q --bare "$TMP/upstream-src" "$TMP/fork.git"
git clone -q "$TMP/fork.git" "$TMP/work"
git -C "$TMP/work" config user.name test
git -C "$TMP/work" config user.email test@example.com

# Put the automation and the fork files on fork master.
mkdir -p "$TMP/work/.github/scripts"
cp "$SCRIPT" "$TMP/work/.github/scripts/sync_upstream_release.sh"
cp "$SCRIPT_DIR/resolve_markdown_conflict.py" "$TMP/work/.github/scripts/"
chmod +x "$TMP/work/.github/scripts/sync_upstream_release.sh"
cat >"$TMP/work/docs/architecture.md" <<'EOF'
# Architecture

## Recovery

When a poll fails, the coordinator tries again.

A unit that does not answer at setup raises no repair issue.
EOF
cat >"$TMP/work/README.md" <<'EOF'
> **This is a fork.** The fork keeps its own README.

# Fork title
EOF
mkdir -p "$TMP/work/.github/workflows"
cat >"$TMP/work/.github/workflows/fork.yml" <<'EOF'
name: Fork
on: push
EOF
jq --indent 2 '.version = "5.0.4.1" | .documentation = "https://github.com/fork/repo"' \
  "$TMP/work/custom_components/gree_custom/manifest.json" >"$TMP/m" &&
  mv "$TMP/m" "$TMP/work/custom_components/gree_custom/manifest.json"
git -C "$TMP/work" add .
git -C "$TMP/work" -c user.name=test -c user.email=test@example.com commit -qm 'Fork patch'
git -C "$TMP/work" tag -a 5.0.4.1 -m 'Release 5.0.4.1'
git -C "$TMP/work" push -q origin master refs/tags/5.0.4.1

export PATH="$BIN:$PATH"
export STATE
export GITHUB_REPOSITORY=test/fork
export UPSTREAM_REPOSITORY=test/upstream
export UPSTREAM_GIT_URL="$TMP/upstream.git"
export DRY_RUN=false

echo '== upstream edits README and manifest: keep the fork README, release =='
release_json 5.0.5
cat >"$TMP/upstream-src/README.md" <<'EOF'
# Upstream title

[![Release](https://img.shields.io/github/v/release/hass-gree/gree-climate)](https://github.com/hass-gree/gree-climate/releases)

Upstream text.
EOF
manifest 5.0.5 "https://github.com/hass-gree/gree-climate"
printf 'frame 5.0.5\n' >"$TMP/upstream-src/code.txt"
cat >"$TMP/upstream-src/docs/architecture.md" <<'EOF'
# Architecture

## Recovery

When a poll fails, the coordinator tries again. A failed command is retried the same way.
EOF
mkdir -p "$TMP/upstream-src/.github/workflows"
cat >"$TMP/upstream-src/.github/workflows/fork.yml" <<'EOF'
name: Upstream
on: push
EOF
cat >"$TMP/upstream-src/.github/workflows/link-issue.yml" <<'EOF'
name: Link issue
on: issue_comment
EOF
git -C "$TMP/upstream-src" add .
git -C "$TMP/upstream-src" -c user.name=upstream -c user.email=upstream@example.com \
  commit -qm 'Release 5.0.5'
git -C "$TMP/upstream-src" -c user.name=upstream -c user.email=upstream@example.com \
  tag -a 5.0.5 -m 'Release 5.0.5'
git -C "$TMP/upstream-src" push -q "$TMP/upstream.git" master refs/tags/5.0.5

cd "$TMP/work"
"$SCRIPT" | tee "$TMP/run1.log"

grep -q 'README conflict as expected; keeping the fork README' "$TMP/run1.log"
grep -q 'Markdown conflict as expected; kept both the fork and upstream text in docs/architecture.md.' "$TMP/run1.log"
grep -qF "Workflow conflict as expected; keeping the fork's .github/workflows/fork.yml" "$TMP/run1.log"
grep -qF "Leaving out upstream .github/workflows/link-issue.yml" "$TMP/run1.log"
grep -qx '5.0.5.1' "$STATE/releases.log"
upstream_commit=$(git -C "$TMP/upstream-src" rev-parse '5.0.5^{commit}')
git -C "$TMP/fork.git" merge-base --is-ancestor "$upstream_commit" master
[[ "$(git -C "$TMP/fork.git" show master:README.md)" == *"The fork keeps its own README"* ]]
[[ "$(git -C "$TMP/fork.git" show master:.github/workflows/fork.yml)" == *"name: Fork"* ]]
if git -C "$TMP/fork.git" cat-file -e master:.github/workflows/link-issue.yml 2>/dev/null; then
  echo 'FAIL: an upstream workflow file reached fork master'
  exit 1
fi
[[ "$(git -C "$TMP/fork.git" show master:custom_components/gree_custom/manifest.json | jq -r .version)" == '5.0.5.1' ]]
[[ "$(git -C "$TMP/fork.git" show master:custom_components/gree_custom/manifest.json | jq -r .documentation)" == 'https://github.com/test/fork' ]]
git -C "$TMP/fork.git" show master:code.txt | grep -qx 'frame 5.0.5'
[[ "$(git -C "$TMP/fork.git" show master:docs/architecture.md)" == *"A failed command is retried the same way."* ]]
[[ "$(git -C "$TMP/fork.git" show master:docs/architecture.md)" == *"A unit that does not answer at setup raises no repair issue."* ]]

echo '== upstream conflicts outside the fork files: fail before pushing =='
release_json 5.0.6
printf 'upstream 5.0.6\n' >"$TMP/upstream-src/code.txt"
manifest 5.0.6 "https://github.com/hass-gree/gree-climate"
git -C "$TMP/upstream-src" add .
git -C "$TMP/upstream-src" -c user.name=upstream -c user.email=upstream@example.com \
  commit -qm 'Release 5.0.6'
git -C "$TMP/upstream-src" -c user.name=upstream -c user.email=upstream@example.com \
  tag -a 5.0.6 -m 'Release 5.0.6'
git -C "$TMP/upstream-src" push -q "$TMP/upstream.git" master refs/tags/5.0.6

# The fork changes the same line, so the merge cannot be resolved by the script.
printf 'fork 5.0.6 local\n' >"$TMP/work/code.txt"
git -C "$TMP/work" add code.txt
git -C "$TMP/work" -c user.name=test -c user.email=test@example.com commit -qm 'Local change'
git -C "$TMP/work" push -q origin master

before=$(git -C "$TMP/fork.git" rev-parse master)
if "$SCRIPT" >"$TMP/run2.log" 2>&1; then
  echo 'FAIL: unexpected conflict did not stop the workflow'
  exit 1
fi
grep -q 'Unexpected merge failure; conflicted path: code.txt' "$TMP/run2.log"
[[ "$(git -C "$TMP/fork.git" rev-parse master)" == "$before" ]]

echo
echo 'All local sync tests passed.'
