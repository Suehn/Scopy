#!/bin/bash
set -euo pipefail

PROJECT_ROOT="$(git rev-parse --show-toplevel)"
cd "${PROJECT_ROOT}"

if [[ -n "$(git status --porcelain)" ]]; then
    echo "Working tree is not clean; commit the release candidate first." >&2
    exit 1
fi
if [[ "$(git rev-parse HEAD)" != "$(git rev-parse main)" ]]; then
    echo "The release candidate must be the tip of main; CI runs there." >&2
    exit 1
fi
bash scripts/release/validate-release-docs.sh

# The tag starts the release, and a published release cannot be withdrawn: tag only a tested commit.
git push origin main
bash scripts/release/require-ci.sh "$(git rev-parse HEAD)"

TAG="$(bash scripts/release/tag-from-doc.sh --ensure)"
if [[ -z "${TAG}" || "${TAG}" != v* ]]; then
    echo "Failed to resolve tag after tagging step." >&2
    exit 1
fi
git push origin "${TAG}"
