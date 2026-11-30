#!/bin/bash
#
# build.sh — package this repo, upload it to S3, and start the CodeBuild
# project that runs the Curation gate (buildspec.yml).
#
# This is the TRIGGER for a build, run from your workstation. It is not one of
# the pipeline phases; those are the scripts in scripts/, run by CodeBuild.
#
# Usage:
#   ./build.sh [--fail] [image-tag]
#
#   (no flag)  Happy path: build with requirements.txt.
#   --fail     Blocked path: upload requirements-broken.txt AS requirements.txt
#              (pyyaml 5.3), so Curation blocks the build. Your working tree is
#              not changed. Aliases: --break, fail, break.
#   image-tag  Optional; defaults to <yyyymmdd-hhmm> (fail-<...> with --fail).
#
# Example:
#   ./build.sh                 # happy path
#   ./build.sh --fail          # blocked path
#   ./build.sh demo-1          # happy path, tag demo-1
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
MODE=safe
case "${1:-}" in
  --fail|--break|fail|break) MODE=fail; shift ;;
  --safe|safe) shift ;;
  -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
  -*) echo "Unknown option: $1 (use --fail, or --help)" >&2; exit 1 ;;
esac

if [ "$MODE" = fail ]; then
  TAG="${1:-fail-$(date +%Y%m%d-%H%M)}"
else
  TAG="${1:-$(date +%Y%m%d-%H%M)}"
fi
# Docker tag rules: [A-Za-z0-9_][A-Za-z0-9_.-]{0,127}
if ! [[ "$TAG" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]]; then
  echo "Invalid image tag: '${TAG}' (letters, digits, _ . -; not starting with . or -)" >&2
  exit 1
fi

echo "Project: ${CB_PROJECT}"
echo "Source:  s3://${CB_BUCKET}/${CB_S3_KEY}"
echo "Tag:     ${TAG}"
if [ "$MODE" = fail ]; then
  echo "Mode:    BLOCKED PATH (requirements-broken.txt uploaded as requirements.txt)"
else
  echo "Mode:    happy path"
fi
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
if [ "$MODE" = fail ]; then
  cp requirements-broken.txt "$STAGE/requirements.txt"
  (cd "$STAGE" && zip -q "$TMPZIP" buildspec.yml requirements.txt)
else
  (cd "$STAGE" && zip -q "$TMPZIP" buildspec.yml)
fi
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
