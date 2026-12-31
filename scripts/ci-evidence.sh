#!/usr/bin/env bash
# Failure evidence without GitHub Actions storage (owner decision 2026-12-31: CI uses no GitHub storage, only
# services that are free without limit). Called from a failed job:
#   scripts/ci-evidence.sh <name> <path>...
# zips the paths that exist into <run_id>-<attempt>-<name>.zip and uploads it to the rolling "ci-evidence" prerelease
# (created if missing), then deletes that release's assets older than 14 days. Needs GH_TOKEN with contents: write;
# a fork pull request has a read-only token, so the calling step is continue-on-error.
set -euo pipefail
name="$1"; shift
tag=ci-evidence
repo="$GITHUB_REPOSITORY"
target="${EVIDENCE_TARGET:-$GITHUB_SHA}"

if ! gh release view "$tag" -R "$repo" >/dev/null 2>&1; then
  gh release create "$tag" -R "$repo" --prerelease --target "$target" --title "CI evidence (failed runs, 14 days)" \
    --notes "Evidence of failed CI runs (test results, screenshots, visual diffs), one zip per failed job, named <run id>-<attempt>-<job>.zip. Assets older than 14 days are deleted by the next failed run."
fi

files=()
for p in "$@"; do if [ -e "$p" ]; then files+=("$p"); fi; done
if [ "${#files[@]}" -gt 0 ]; then
  zip_path="${RUNNER_TEMP:-/tmp}/${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}-${name}.zip"
  zip -qry "$zip_path" "${files[@]}"
  gh release upload "$tag" -R "$repo" "$zip_path" --clobber
  url="https://github.com/$repo/releases/download/$tag/$(basename "$zip_path")"
  echo "::notice title=ci-evidence::$url"
  echo "Failure evidence: $url" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
else
  echo "No evidence files to publish."
fi

cutoff="$(python3 -c 'import datetime as d; print((d.datetime.now(d.timezone.utc)-d.timedelta(days=14)).strftime("%Y-%m-%dT%H:%M:%SZ"))')"
release_id="$(gh api "repos/$repo/releases/tags/$tag" --jq .id)"
gh api --paginate "repos/$repo/releases/$release_id/assets?per_page=100" --jq ".[] | select(.created_at < \"$cutoff\") | .id" |
  while read -r id; do
    if [ -n "$id" ]; then gh api -X DELETE "repos/$repo/releases/assets/$id" && echo "Deleted old evidence asset $id"; fi
  done
