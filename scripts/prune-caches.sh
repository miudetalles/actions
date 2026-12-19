#!/usr/bin/env bash
# Prunes GitHub Actions caches of this repository, keeping the latest N "builds":
#   - npm caches (node-cache-*): newest N
#   - buildkit index caches (index-<scope>-*): newest N per scope
#   - buildkit blobs: kept only if touched since (oldest kept index - 10 min)
# Other caches are left to GitHub's LRU eviction (10 GB limit).
#
# Env: GH_TOKEN, REPO (owner/name), KEEP (default 2), DRY_RUN (true|false, default false)

set -Eeuo pipefail

REPO="${REPO:?REPO is required}"
KEEP="${KEEP:-2}"
DRY_RUN="${DRY_RUN:-false}"
MARGIN_SECONDS=600

# Do not touch caches while other runner runs may be restoring them.
for status in in_progress queued; do
  busy="$(gh api "repos/${REPO}/actions/workflows/runner.yml/runs?status=${status}&per_page=1" -q .total_count)"
  if [ "${busy}" != "0" ]; then
    echo "Runner runs are ${status}; skipping cache pruning."
    exit 0
  fi
done

caches="$(gh api --paginate "repos/${REPO}/actions/caches?per_page=100" -q '.actions_caches[]' | jq -s '.')"

ids="$(jq -r --argjson keep "${KEEP}" --argjson margin "${MARGIN_SECONDS}" '
  def ts: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
  def newest_first: sort_by(.last_accessed_at | ts) | reverse;

  ( [ .[] | select(.key | startswith("node-cache-")) ] | newest_first | .[$keep:] ) as $old_npm
  |
  ( [ .[] | select(.key | startswith("index-")) ]
    | group_by(.key | sub("^index-"; "") | sub("-[0-9]+-[0-9a-f]+#[0-9]+$"; ""))
    | map(newest_first) ) as $groups
  |
  ( $groups | map(.[$keep:]) | add // [] ) as $old_index
  |
  ( $groups | map(.[:$keep]) | add // [] ) as $kept_index
  |
  ( if ($kept_index | length) == 0 then null
    else ($kept_index | map(.last_accessed_at | ts) | min) - $margin end ) as $cutoff
  |
  ( if $cutoff == null then []
    else [ .[] | select(.key | startswith("buildkit-blob-"))
               | select((.last_accessed_at | ts) < $cutoff) ] end ) as $old_blobs
  |
  ($old_npm + $old_index + $old_blobs) | .[] | .id
' <<<"${caches}")"

total="$(jq 'length' <<<"${caches}")"
count="$(printf '%s\n' "${ids}" | grep -c . || true)"
echo "Caches: ${total} total, ${count} to delete (keep=${KEEP}, dry_run=${DRY_RUN})."

[ "${count}" -gt 0 ] || exit 0
for id in ${ids}; do
  if [ "${DRY_RUN}" = "true" ]; then
    echo "[dry-run] would delete cache ${id}"
  else
    gh api -X DELETE "repos/${REPO}/actions/caches/${id}" >/dev/null && echo "Deleted cache ${id}"
  fi
done
