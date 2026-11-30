#!/bin/bash
# Package this repo, upload it to S3, and start the CodeBuild build.
#
# Usage:  ./build.sh [safe|break] [tag]
#   ./build.sh            happy path (requirements.txt)
#   ./build.sh break      blocked path (requirements-broken.txt, pyyaml==5.3)
#   ./build.sh safe v1    happy path with image tag v1
set -e
cd "$(dirname "$0")"

# --- Settings (put your real values in build.local.env, which git ignores) ---
AWS_PROFILE="default"
BUCKET="<codebuild-source-bucket>"
S3_KEY="curation-gate/source.zip"
PROJECT="<codebuild-project>"
REGION="us-east-1"
# Filled into the uploaded copy of buildspec.yml (the tracked file keeps placeholders)
JFROG_HOST="<jfrog-host>"
JFROG_REPO="<repo-pypi-virtual>"
ECR_REPO="<image-repo>"
JFROG_SECRET_ID="<secret-name>"
[ -f build.local.env ] && source build.local.env

MODE="${1:-safe}"  # "safe" (happy path) or "break" (vulnerable deps)
# Support both ./build.sh break and ./build.sh --break (also fail/--fail)
MODE="${MODE#--}"
TAG="${2:-$(date +%Y%m%d-%H%M)}"

echo "Curation gate sample — Build"
echo "======================================"
echo "Tag:  $TAG"
echo "Mode: $MODE"

# Select requirements file based on mode
if [ "$MODE" = "break" ] || [ "$MODE" = "fail" ]; then
  echo "BREAK MODE: Using vulnerable dependencies (pyyaml==5.3)"
  REQUIREMENTS_FILE="requirements-broken.txt"
else
  echo "SAFE MODE: Using approved dependencies"
  REQUIREMENTS_FILE="requirements.txt"
fi

# Stage the files that go into the zip: everything git tracks, with the
# selected requirements file as requirements.txt
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
git ls-files | grep -v '^requirements' | while read -r f; do
  [ -e "$f" ] && mkdir -p "$STAGE/$(dirname "$f")" && cp "$f" "$STAGE/$f"
done
cp "$REQUIREMENTS_FILE" "$STAGE/requirements.txt"

# Fill buildspec placeholders in the staged copy
sed -i \
  -e "s|<jfrog-host>|${JFROG_HOST}|" \
  -e "s|<repo-pypi-virtual>|${JFROG_REPO}|" \
  -e "s|<image-repo>|${ECR_REPO}|" \
  -e "s|<secret-name>|${JFROG_SECRET_ID}|g" \
  -e "s|<region>|${REGION}|" \
  "$STAGE/buildspec.yml"
if grep -q '"<' "$STAGE/buildspec.yml"; then
  echo "buildspec.yml still has <placeholders>; set them in build.local.env" >&2
  exit 1
fi

(cd "$STAGE" && zip -qr source.zip .)

aws s3 cp "$STAGE/source.zip" "s3://${BUCKET}/${S3_KEY}" --region "$REGION" --profile "$AWS_PROFILE" --quiet

BUILD_ID=$(aws codebuild start-build --project-name "$PROJECT" --region "$REGION" --profile "$AWS_PROFILE" \
  --environment-variables-override "name=IMAGE_TAG,value=${TAG},type=PLAINTEXT" \
  --query 'build.id' --output text)

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text --profile "$AWS_PROFILE")
echo ""
echo "Build started: $BUILD_ID"
echo "Console: https://${REGION}.console.aws.amazon.com/codesuite/codebuild/${ACCOUNT_ID}/projects/${PROJECT}/build/${BUILD_ID//:/%3A}/?region=${REGION}"
