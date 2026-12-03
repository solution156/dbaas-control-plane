#!/usr/bin/env bash
set -euo pipefail
: "${GOPROXY:?}" "${POSTGRES_TEST_IMAGE:?}" "${HARBOR_IMAGE_REPO:?}"
[[ "$HARBOR_IMAGE_REPO" =~ ^[a-z0-9.-]+(:[0-9]+)?/[a-z0-9][a-z0-9._/-]+$ ]]
[[ "$GOPROXY" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._/-]*)?$ ]]
[[ "$POSTGRES_TEST_IMAGE" == "${HARBOR_IMAGE_REPO%%/*}/"* && "$POSTGRES_TEST_IMAGE" =~ @sha256:[a-f0-9]{64}$ ]]
docker image inspect "$POSTGRES_TEST_IMAGE" --format '{{.Id}}' >/dev/null
