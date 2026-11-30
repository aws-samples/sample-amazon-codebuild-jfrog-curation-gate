#!/bin/bash
#
# Build phase.
#
# Runs the Docker build THROUGH the JFrog CLI so the build and its resolved
# dependencies are recorded in JFrog. The curated pip configuration is handed
# to the Dockerfile as a temporary BuildKit secret: it is mounted only for the
# `pip install` step, never stored in an image layer or the image metadata,
# and never passed on a command line.
#
set -uo pipefail

# Pick up ECR_URI computed in the pre-build phase.
source /tmp/build-env.sh
source "$(dirname "$0")/curated-config.sh"

# The marker post-build.sh requires before it will push. Clear any stale one.
PASS_MARKER=/tmp/curated-build-passed
rm -f "$PASS_MARKER"

echo "=== STEP 2: curated docker build ==="

# Fail closed again: never start a build without valid curated configuration.
require_curated_config || exit 1

# --- Write the curated pip config to a private temp file ---------------------
umask 077
PIP_CONF=$(mktemp /tmp/pip-curated.XXXXXX)
trap 'rm -f "$PIP_CONF"' EXIT

{
  echo "[global]"
  printf 'index-url = https://%s:%s@%s/artifactory/api/pypi/%s/simple\n' \
    "$(uri_encode "$JFROG_USER")" "$(uri_encode "$JFROG_TOKEN")" \
    "$JFROG_HOST" "$JFROG_REPO"
} > "$PIP_CONF"

# Tee the output to a log file. The post-build gate parses this log to
# extract the block reason if Curation rejects a package. Any credentials in
# URLs are stripped before the output reaches the console or the log.
DOCKER_BUILDKIT=1 jf docker build --no-cache --progress=plain \
  --secret id=pipconf,src="$PIP_CONF" \
  -t "${ECR_URI}:${IMAGE_TAG}" . 2>&1 | redact_urls | tee /tmp/docker-build.log

# IMPORTANT: read the exit code of the BUILD, not of `sed`/`tee`.
# PIPESTATUS[0] is the first command's real exit code. This is why
# buildspec.yml forces `shell: bash`; `sh` has no PIPESTATUS.
BUILD_EXIT=${PIPESTATUS[0]}

if [ "$BUILD_EXIT" -eq 0 ]; then
  docker tag "${ECR_URI}:${IMAGE_TAG}" "${ECR_URI}:latest"
  touch "$PASS_MARKER"
  echo "============================================"
  echo "DOCKER BUILD SUCCESSFUL"
  echo "ALL DEPENDENCIES APPROVED BY JFROG CURATION"
  echo "============================================"
else
  # A blocked package -> HTTP 403 -> pip fails -> RUN layer fails ->
  # jf docker build exits non-zero. Fail the build so CodeBuild sets
  # CODEBUILD_BUILD_SUCCEEDING=0, which the post-build gate keys off.
  echo "Build failed (exit $BUILD_EXIT) — see post-build for the block reason"
  exit 1
fi
