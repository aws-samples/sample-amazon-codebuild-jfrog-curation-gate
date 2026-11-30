#!/bin/bash
#
# build.sh — package this repo, upload it to S3, and start the CodeBuild
# project that runs the Curation gate (buildspec.yml).
#
# This is the TRIGGER for a build, run from your workstation. It is not one of
# the pipeline phases; those are the scripts in scripts/, run by CodeBuild.
#
# Usage:
#   CB_BUCKET=<bucket> CB_PROJECT=<project> ./build.sh [image-tag]
#
# Required environment:
#   CB_BUCKET    S3 bucket your CodeBuild project uses as its source
#   CB_PROJECT   CodeBuild project name
# Optional environment:
#   CB_S3_KEY    Object key of the source zip (default: curation-gate/source.zip)
#                Must match the source location configured on the project.
#   AWS_REGION   Region (default: AWS_DEFAULT_REGION, then us-east-1)
#   AWS_PROFILE  Standard AWS CLI profile selection
#
# Optional buildspec values. buildspec.yml in git keeps <placeholders>; when
# these are set, build.sh fills them in the PACKAGED copy only:
#   JFROG_HOST       -> <jfrog-host>
#   JFROG_REPO       -> <repo-pypi-virtual>
#   ECR_REPO         -> <image-repo>
#   JFROG_SECRET_ID  -> <secret-name>   (Secrets Manager secret name)
#   AWS_REGION       -> <region>
# If any placeholder is still left in the packaged buildspec, build.sh stops
# before uploading.
#
# Put these in build.local.env (git-ignored) to avoid typing them each time;
# build.sh loads that file if it exists.
#
# Only files tracked by git are packaged, taken from your working tree, so a
# local edit such as `cp requirements-broken.txt requirements.txt` is included
# while ignored and untracked files (local configs, logs) are not.
#
set -euo pipefail

cd "$(dirname "$0")"

# Optional local settings (git-ignored). See build.local.env.
if [ -f build.local.env ]; then
  # shellcheck source=/dev/null
  source build.local.env
fi

: "${CB_BUCKET:?set CB_BUCKET to the S3 bucket of your CodeBuild source}"
: "${CB_PROJECT:?set CB_PROJECT to your CodeBuild project name}"
CB_S3_KEY="${CB_S3_KEY:-curation-gate/source.zip}"
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"
TAG="${1:-$(date +%Y%m%d-%H%M)}"

echo "Project: ${CB_PROJECT}"
echo "Source:  s3://${CB_BUCKET}/${CB_S3_KEY}"
echo "Tag:     ${TAG}"
echo

# --- Package tracked files ---------------------------------------------------
TMPDIR_PKG=$(mktemp -d -t curation-gate-XXXXXX)
trap 'rm -rf "$TMPDIR_PKG"' EXIT
TMPZIP="${TMPDIR_PKG}/source.zip"

echo "Packaging tracked files..."
git ls-files -z | while IFS= read -r -d '' f; do
  [ -e "$f" ] && printf '%s\n' "$f"   # skip tracked files deleted locally
done | zip -q "$TMPZIP" -@

# --- Fill buildspec placeholders in the packaged copy -------------------------
STAGE="${TMPDIR_PKG}/stage"
mkdir -p "$STAGE"
cp buildspec.yml "$STAGE/buildspec.yml"

fill() {  # fill <placeholder> <value>
  local placeholder="$1" value="$2"
  [ -n "$value" ] || return 0
  if ! [[ "$value" =~ ^[A-Za-z0-9._/:-]+$ ]]; then
    echo "Invalid characters in value for <${placeholder}>" >&2
    exit 1
  fi
  sed -i "s|<${placeholder}>|${value}|g" "$STAGE/buildspec.yml"
}
fill jfrog-host        "${JFROG_HOST:-}"
fill repo-pypi-virtual "${JFROG_REPO:-}"
fill image-repo        "${ECR_REPO:-}"
fill secret-name       "${JFROG_SECRET_ID:-}"
fill region            "$REGION"

if LEFT=$(grep -oE '"<[a-z-]+>' "$STAGE/buildspec.yml" | sort -u | tr -d '"' | tr '\n' ' ') \
   && [ -n "$LEFT" ]; then
  echo "buildspec.yml still has placeholders: ${LEFT}" >&2
  echo "Set them in build.local.env (see the list at the top of build.sh)." >&2
  exit 1
fi
(cd "$STAGE" && zip -q "$TMPZIP" buildspec.yml)
echo "  $(du -h "$TMPZIP" | cut -f1) packaged"

# --- Upload ------------------------------------------------------------------
echo "Uploading to S3..."
aws s3 cp "$TMPZIP" "s3://${CB_BUCKET}/${CB_S3_KEY}" --region "$REGION" --quiet
echo "  Uploaded"

# --- Start the build ---------------------------------------------------------
echo "Starting CodeBuild..."
BUILD_ID=$(aws codebuild start-build \
  --project-name "$CB_PROJECT" --region "$REGION" \
  --environment-variables-override "name=IMAGE_TAG,value=${TAG},type=PLAINTEXT" \
  --query 'build.id' --output text)
echo "  Build ID: ${BUILD_ID}"

# --- Wait for the result -----------------------------------------------------
echo "Waiting for build..."
LAST_PHASE=""
while true; do
  read -r STATUS PHASE < <(aws codebuild batch-get-builds --ids "$BUILD_ID" \
    --region "$REGION" --query 'builds[0].[buildStatus,currentPhase]' --output text)

  if [ "$STATUS" = "IN_PROGRESS" ]; then
    if [ "$PHASE" != "$LAST_PHASE" ]; then
      echo "  ${PHASE}"
      LAST_PHASE="$PHASE"
    fi
    sleep 15
    continue
  fi

  LOGS=$(aws codebuild batch-get-builds --ids "$BUILD_ID" --region "$REGION" \
    --query 'builds[0].logs.deepLink' --output text 2>/dev/null || true)
  echo
  if [ "$STATUS" = "SUCCEEDED" ]; then
    echo "BUILD SUCCEEDED — image tag ${TAG} pushed to ECR"
  else
    echo "BUILD ${STATUS} — no image pushed. See the post_build output for the reason."
  fi
  if [ -n "$LOGS" ] && [ "$LOGS" != "None" ]; then
    echo "Logs: ${LOGS}"
  fi
  if [ "$STATUS" = "SUCCEEDED" ]; then exit 0; else exit 1; fi
done
