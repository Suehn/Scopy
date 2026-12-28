#!/bin/bash
# Waits until CI and Hosted TSan have passed for a commit on main; fails as soon as one of them did not.
set -euo pipefail

COMMIT="${1:?Usage: scripts/release/require-ci.sh <commit>}"
REPOSITORY="${GITHUB_REPOSITORY:-Suehn/Scopy}"
POLL_SECONDS="${SCOPY_CI_POLL_SECONDS:-30}"
DEADLINE=$((SECONDS + 5400))

for workflow in ci.yml tsan.yml; do
    while true; do
        # A failed query counts as pending; the deadline bounds it.
        state="$(gh api "repos/${REPOSITORY}/actions/workflows/${workflow}/runs?branch=main&head_sha=${COMMIT}" --jq '
            .workflow_runs
            | if any(.conclusion == "success") then "passed"
              elif length > 0 and all(.status == "completed") then "failed"
              else "pending" end')" || state="pending"
        case "${state}" in
        passed)
            echo "${workflow} passed for ${COMMIT}"
            break
            ;;
        failed)
            echo "${workflow} did not pass for ${COMMIT}; fix or rerun it before releasing." >&2
            exit 1
            ;;
        esac
        if ((SECONDS >= DEADLINE)); then
            echo "Timed out waiting for ${workflow} on ${COMMIT}." >&2
            exit 1
        fi
        sleep "${POLL_SECONDS}"
    done
done
