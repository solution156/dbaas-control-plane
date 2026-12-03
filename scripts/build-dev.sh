#!/usr/bin/env bash
set -euo pipefail
: "${GO_IMAGE:?Set approved digest-pinned Go builder}" "${GOPROXY:?Set internal Go proxy}"
: "${POSTGRES_TEST_IMAGE:?Set approved PostgreSQL test digest}"
: "${HARBOR_IMAGE_REPO:?Set Harbor hostname/project/image}" "${HARBOR_ROBOT_USER:?}" "${HARBOR_ROBOT_PASSWORD:?}"
: "${CI_COMMIT_SHA:?}" "${TARGET_ARCH:?Set Talos worker architecture}"
[[ "$CI_COMMIT_SHA" == "$(git rev-parse HEAD)" && -z "$(git status --porcelain)" ]]
[[ "$HARBOR_IMAGE_REPO" =~ ^[a-z0-9.-]+(:[0-9]+)?/[a-z0-9][a-z0-9._/-]+$ ]]
[[ "$TARGET_ARCH" =~ ^(amd64|arm64)$ && "$GOPROXY" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._/-]*)?$ ]]
[[ "$GO_IMAGE" == "${HARBOR_IMAGE_REPO%%/*}/"* && "$GO_IMAGE" =~ @sha256:[a-f0-9]{64}$ ]]
[[ "$POSTGRES_TEST_IMAGE" == "${HARBOR_IMAGE_REPO%%/*}/"* && "$POSTGRES_TEST_IMAGE" =~ @sha256:[a-f0-9]{64}$ ]]
host=${HARBOR_IMAGE_REPO%%/*}; image=$HARBOR_IMAGE_REPO:$CI_COMMIT_SHA-$TARGET_ARCH
export DOCKER_CONFIG; DOCKER_CONFIG=$(mktemp -d); chmod 700 "$DOCKER_CONFIG"
trap 'rm -rf -- "$DOCKER_CONFIG"' EXIT
printf '%s' "$HARBOR_ROBOT_PASSWORD" | docker login --username "$HARBOR_ROBOT_USER" --password-stdin "$host" >/dev/null
# Registry project enforces immutability. Reruns use an already-reviewed artifact rather than replacing the tag.
docker build --platform "linux/$TARGET_ARCH" --build-arg "GO_IMAGE=$GO_IMAGE" \
  --build-arg "GOPROXY=$GOPROXY" --build-arg GOSUMDB=off \
  --label "org.opencontainers.image.revision=$CI_COMMIT_SHA" -f build/Dockerfile -t "$image" .
mkdir -p build-evidence
# The runner provisions and checks freshness of its internal Trivy DB before opening the job.
trivy image --image-src docker --skip-db-update --skip-java-db-update --offline-scan \
  --scanners vuln --severity HIGH,CRITICAL --exit-code 1 --format json --output build-evidence/scan.json "$image"
trivy image --image-src docker --skip-db-update --skip-java-db-update --offline-scan \
  --format cyclonedx --output build-evidence/sbom.json "$image"
docker push "$image" | tee "$DOCKER_CONFIG/push.log"
digest=$(awk '/digest: sha256:/ {for(i=1;i<NF;i++) if ($i=="digest:") print $(i+1)}' "$DOCKER_CONFIG/push.log")
[[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]]
inspect=(skopeo inspect --authfile "$DOCKER_CONFIG/config.json" --override-os linux --override-arch "$TARGET_ARCH")
read -r actual _ < <("${inspect[@]}" --raw "docker://$image" | sha256sum)
[[ sha256:$actual == "$digest" ]]
config=$("${inspect[@]}" --config "docker://$HARBOR_IMAGE_REPO@$digest")
python3 -c 'import json, sys; d=json.load(sys.stdin); assert d["architecture"]==sys.argv[1] and d["config"]["Labels"]["org.opencontainers.image.revision"]==sys.argv[2]' "$TARGET_ARCH" "$CI_COMMIT_SHA" <<< "$config"
printf '%s@%s
' "$HARBOR_IMAGE_REPO" "$digest" > build-evidence/image.txt
printf '%s
' "$CI_COMMIT_SHA" > build-evidence/source-sha.txt
