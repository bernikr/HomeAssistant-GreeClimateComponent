#!/usr/bin/env bash
# Merge the latest upstream release into master and publish the matching fork
# release. The fork release is the upstream version plus one numeric component
# (5.0.3 -> 5.0.3.1), because the fork keeps a small local patch on master.
# Each sync adds a single merge commit to master that also carries the fork
# version, so the tag points at it.
#
# Environment:
#   UPSTREAM_REPOSITORY  upstream repo as owner/name
#   UPSTREAM_TAG         optional release tag to sync instead of the latest stable
#   UPSTREAM_GIT_URL     optional clone URL (used by the local tests)
#   DRY_RUN              "true" to build the commits without pushing or releasing
#   GITHUB_REPOSITORY    fork repo as owner/name (set by GitHub Actions)
#   GH_TOKEN             token for the GitHub API and gh release

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

UPSTREAM_REPOSITORY="${UPSTREAM_REPOSITORY:-RobHofmann/HomeAssistant-GreeClimateComponent}"
UPSTREAM_GIT_URL="${UPSTREAM_GIT_URL:-https://github.com/${UPSTREAM_REPOSITORY}.git}"
REPOSITORY="${GITHUB_REPOSITORY:-}"
MANIFEST="custom_components/gree_custom/manifest.json"
FORK_DOCUMENTATION="${FORK_DOCUMENTATION:-https://github.com/${REPOSITORY}}"
FORK_ISSUE_TRACKER="${FORK_DOCUMENTATION}/issues"
DRY_RUN="${DRY_RUN:-false}"

log() {
  printf '%s\n' "$*"
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

[[ -n "$REPOSITORY" ]] || die "GITHUB_REPOSITORY is not set"

# Fetch the upstream release metadata. /releases/latest only returns published,
# non-prerelease releases, which is what a HACS install should track.
if [[ -n "${UPSTREAM_TAG:-}" ]]; then
  release_json=$(gh api "repos/${UPSTREAM_REPOSITORY}/releases/tags/${UPSTREAM_TAG}")
else
  release_json=$(gh api "repos/${UPSTREAM_REPOSITORY}/releases/latest")
fi

upstream_tag=$(jq -r '.tag_name // empty' <<<"$release_json")
[[ -n "$upstream_tag" ]] || die "could not determine the upstream release tag"
fork_tag="${upstream_tag}.1"

if [[ ! "$upstream_tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]; then
  die "unsupported upstream tag '$upstream_tag'"
fi

if gh release view "$fork_tag" --repo "$REPOSITORY" >/dev/null 2>&1; then
  log "Fork release $fork_tag already exists; nothing to do."
  exit 0
fi

log "Latest upstream release: $upstream_tag (fork release: $fork_tag)"

# The upstream tag is the release commit. Fetch it explicitly so this works
# even when the release tag is not on the default branch.
git remote add upstream "$UPSTREAM_GIT_URL" 2>/dev/null || true
git fetch --force --no-tags upstream "+refs/tags/${upstream_tag}:refs/tags/${upstream_tag}"
upstream_commit=$(git rev-parse "refs/tags/${upstream_tag}^{commit}")

git fetch --force origin "refs/tags/${fork_tag}:refs/tags/${fork_tag}" 2>/dev/null || true

# Write the manifest for a fork release: the fork's build version and its own
# documentation and issue URL. Any other manifest field the fork wants to keep
# has to be applied here, because the upstream merge starts from upstream's
# manifest.
set_manifest() {
  local version=$1 tmp
  tmp=$(mktemp)
  jq --indent 2 --arg v "$version" --arg d "$FORK_DOCUMENTATION" \
    --arg i "$FORK_ISSUE_TRACKER" \
    '.version = $v | .documentation = $d | .issue_tracker = $i' "$MANIFEST" >"$tmp"
  mv "$tmp" "$MANIFEST"
}

notes_file=$(mktemp)
upstream_body=$(jq -r '.body // ""' <<<"$release_json")
{
  if [[ -n "$upstream_body" ]]; then
    printf '%s\n\n' "$upstream_body"
  fi
  printf -- '---\n\n'
  printf "**Fork build:** \`%s\` is upstream [\`%s\`](https://github.com/%s/releases/tag/%s) plus this fork's local polling patch on \`master\`.\n" \
    "$fork_tag" "$upstream_tag" "$UPSTREAM_REPOSITORY" "$upstream_tag"
} >"$notes_file"

publish_release() {
  local -a args=(
    release create "$fork_tag"
    --repo "$REPOSITORY"
    --title "$fork_tag"
    --notes-file "$notes_file"
  )
  if [[ "$(jq -r '.prerelease // false' <<<"$release_json")" == "true" ]]; then
    args+=(--prerelease)
  fi
  gh "${args[@]}"
}

# GitHub refuses a push that creates or updates a workflow file when the push
# uses the workflow token. Upstream edits .github/workflows too, so a sync that
# carried those files would be rejected. Keep the fork's workflow files and log
# what upstream wanted to change.
keep_fork_workflows() {
  local path
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    if git cat-file -e "HEAD:${path}" 2>/dev/null; then
      log "Keeping the fork's ${path}. The workflow token cannot push workflow changes."
      git restore --source=HEAD --staged --worktree -- "$path"
    else
      log "Leaving out upstream ${path}. The workflow token cannot push workflow changes."
      git rm -q --cached -- "$path"
      rm -f -- "$path"
    fi
  done < <(git diff --name-only --diff-filter=ACDMRT HEAD -- .github/workflows)
}

# If a previous run pushed the tag but died before creating the release, just
# publish the release for the existing tag.
if git rev-parse -q --verify "refs/tags/${fork_tag}" >/dev/null; then
  log "Tag $fork_tag already exists; publishing its release."
  if [[ "$DRY_RUN" == "true" ]]; then
    log "Dry run: would create the GitHub release for the existing tag."
    exit 0
  fi
  publish_release
  exit 0
fi

if git merge-base --is-ancestor "$upstream_commit" HEAD; then
  log "Upstream $upstream_tag is already part of master."
  set_manifest "$fork_tag"
  if ! git diff --quiet -- "$MANIFEST"; then
    git add "$MANIFEST"
    git commit -m "Release ${fork_tag}"
  fi
else
  # The fork owns the files that upstream also edits: the manifest carries the
  # fork build version and its links, the README carries the fork banner and its
  # own links, and the workflow files cannot be pushed with the workflow token.
  # Upstream touches all three in a release, so a conflict in exactly these files
  # is expected. Markdown docs also get local notes, and upstream edits next to
  # them can conflict; keep both sides when the paragraph changes do not
  # overlap. Take upstream's manifest and let set_manifest apply the fork fields,
  # keep the fork README and workflow files, then commit once: master gets one
  # merge commit per upstream release instead of restore + merge + release.
  log "Merging upstream $upstream_tag into master."
  if ! git merge --no-commit --no-ff "$upstream_commit"; then
    mapfile -t conflicted < <(git diff --name-only --diff-filter=U)
    if [[ ${#conflicted[@]} -eq 0 ]]; then
      git merge --abort 2>/dev/null || true
      die "could not merge upstream $upstream_tag; git reported no conflicted paths"
    fi
    for path in "${conflicted[@]}"; do
      case "$path" in
        "$MANIFEST")
          log "Manifest conflict as expected; taking upstream's ${MANIFEST}."
          git checkout --theirs -- "$MANIFEST"
          ;;
        README.md)
          log "README conflict as expected; keeping the fork README."
          git checkout --ours -- README.md
          git add -- README.md
          ;;
        .github/workflows/*)
          log "Workflow conflict as expected; keeping the fork's ${path}."
          if git cat-file -e "HEAD:${path}" 2>/dev/null; then
            git checkout HEAD -- "$path"
            git add -- "$path"
          else
            git rm -q --cached -- "$path"
            rm -f -- "$path"
          fi
          ;;
        *.md)
          git checkout --conflict=diff3 -- "$path"
          if ! python3 "$SCRIPT_DIR/resolve_markdown_conflict.py" "$path"; then
            git merge --abort 2>/dev/null || true
            log "Unexpected merge failure; conflicted path: $path"
            die "could not merge upstream $upstream_tag cleanly; resolve this on master and rerun the workflow"
          fi
          log "Markdown conflict as expected; kept both the fork and upstream text in ${path}."
          git add -- "$path"
          ;;
        *)
          git merge --abort 2>/dev/null || true
          log "Unexpected merge failure; conflicted path: $path"
          die "could not merge upstream $upstream_tag cleanly; resolve this on master and rerun the workflow"
          ;;
      esac
    done
  fi

  log "Recording fork release $fork_tag in the merge commit."
  keep_fork_workflows
  set_manifest "$fork_tag"
  git add "$MANIFEST"
  git commit -m "Sync upstream release ${upstream_tag} (fork ${fork_tag})"
fi

git tag -a "$fork_tag" -m "Release ${fork_tag} (upstream ${upstream_tag})"

if [[ "$DRY_RUN" == "true" ]]; then
  log "Dry run: would push master and tag $fork_tag, then create the GitHub release."
  log "Dry run: manifest version in the merge commit is $(jq -r '.version' "$MANIFEST")."
  exit 0
fi

log "Pushing master and tag $fork_tag."
git push --atomic origin HEAD:master "refs/tags/${fork_tag}"

log "Creating GitHub release $fork_tag."
publish_release
log "Released $fork_tag."
