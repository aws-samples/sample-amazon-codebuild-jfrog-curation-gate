#!/bin/bash
#
# Post-build phase — the gate.
#
# On success: push the trusted image to the registry (and optionally deploy).
# On failure: turn the opaque HTTP 403 into a human-readable verdict
#             (policy + condition + CVE IDs), then fail the pipeline so
#             nothing ships.
#
# Push only if BOTH are true (fail closed):
#   - CodeBuild reports every earlier phase succeeded, and
#   - docker-build.sh left its pass marker, which it writes only after a
#     curated build with validated configuration succeeded.
#
set -e

if [ ! -f /tmp/build-env.sh ] || [ ! -f /tmp/docker-build.log ]; then
  # pre_build failed (for example, missing curated configuration), so the
  # Docker build never ran. Nothing exists to push.
  echo "============================================"
  echo "BUILD DID NOT RUN — SETUP OR CONFIGURATION FAILED"
  echo "See the pre_build phase output for the reason."
  echo "PIPELINE FAILED — SKIPPING REGISTRY PUSH"
  echo "============================================"
  exit 1
fi

# Pick up ECR_URI computed in the pre-build phase.
source /tmp/build-env.sh

if [ "${CODEBUILD_BUILD_SUCCEEDING:-0}" = "1" ] && [ -f /tmp/curated-build-passed ]; then
  # ==========================================================================
  # HAPPY PATH — every dependency was approved by Curation
  # ==========================================================================
  echo "=== STEP 3: push trusted image ==="
  docker push "${ECR_URI}:${IMAGE_TAG}"
  docker push "${ECR_URI}:latest"
  echo "PUSH SUCCESSFUL"

  # --- STEP 4 (optional): deploy the freshly pushed, trusted image ----------
  if [ -f ./scripts/deploy.sh ]; then
    echo "=== STEP 4: deploy ==="
    bash ./scripts/deploy.sh
  fi

  echo "PIPELINE COMPLETE — ${ECR_URI}:${IMAGE_TAG}"

else
  LOG=/tmp/docker-build.log

  # Was this a Curation block? pip reports a 403 from the curated repo, e.g.
  #   ERROR: HTTP error 403 while getting https://.../PyYAML-5.3.tar.gz#sha256=...
  #   ERROR: ... HTTP Error 403: Forbidden for url: https://.../pkg-1.0-py3-none-any.whl
  BLOCK_LINE=$(grep -m1 -E 'HTTP [Ee]rror 403' "$LOG" 2>/dev/null || true)

  if [ -z "$BLOCK_LINE" ]; then
    # ========================================================================
    # FAILED, NOT BY CURATION — show the actual error instead of guessing
    # ========================================================================
    echo "============================================"
    echo "BUILD FAILED — NOT A CURATION BLOCK"
    echo "============================================"
    echo "  Reason (from the build output):"
    REASON=$(grep -E '(^|[[:space:]])(ERROR|Error|error)[: ]' "$LOG" 2>/dev/null | tail -n 10 || true)
    if [ -z "$REASON" ]; then
      REASON=$(tail -n 15 "$LOG" 2>/dev/null || true)
    fi
    printf '%s\n' "${REASON:-  (no build output captured)}" | sed 's/^/    /'
    echo "============================================"
    echo "PIPELINE FAILED — SKIPPING REGISTRY PUSH"
    echo "============================================"
    exit 1
  fi

  # ==========================================================================
  # BLOCKED PATH — Curation rejected a package; explain why, then fail
  # ==========================================================================
  echo "============================================"
  echo "BLOCKED BY JFROG CURATION"
  echo "============================================"

  # 1. Extract the offending package + version from the file name in the 403
  #    URL. sdist: <name>-<version>.tar.gz   wheel: <name>-<version>-<tags>.whl
  BLOCKED_FILE=$(printf '%s\n' "$BLOCK_LINE" \
                   | grep -oE 'https?://[^[:space:]]+' | head -1 \
                   | sed -E 's/[#?].*$//; s#.*/##' || true)
  case "$BLOCKED_FILE" in
    *.whl)
      PKG_NAME=$(echo "$BLOCKED_FILE" | cut -d- -f1)
      PKG_VERSION=$(echo "$BLOCKED_FILE" | cut -d- -f2) ;;
    *.tar.gz|*.zip|*.tar.bz2)
      BASE=$(echo "$BLOCKED_FILE" | sed -E 's/\.(tar\.gz|tar\.bz2|zip)$//')
      PKG_NAME="${BASE%-*}"
      PKG_VERSION="${BASE##*-}" ;;
    *)
      PKG_NAME=""; PKG_VERSION="" ;;
  esac
  # PyPI name normalization: lowercase, runs of . _ - become a single -.
  PKG_NAME=$(echo "$PKG_NAME" | tr '[:upper:]' '[:lower:]' | sed -E 's/[._-]+/-/g')

  echo "  Package: ${PKG_NAME:-unknown}==${PKG_VERSION:-unknown}"
  if [ -z "$PKG_NAME" ]; then
    echo "  403 from the curated repo:"
    echo "    ${BLOCK_LINE}"
  fi

  # 2. Ask the Curation audit API which policy fired.
  #    Returns policy name, matched condition, and category.
  if [ -n "${PKG_NAME}" ]; then
    jf api "/xray/api/v1/curation/audit/packages?package_name=${PKG_NAME}&package_version=${PKG_VERSION}&num_of_rows=1" 2>/dev/null \
      | jq -r '.data[]?.policies[]? |
          "  Policy:    \(.policy_name)\n  Condition: \(.condition_name)\n  Category:  \(.condition_category)"' \
      || echo "  (audit API returned no policy detail)"
  fi

  # 3. Ask curation-audit for CVE IDs and a compliant recommendation.
  #    Requires "pass-through for Curation audit" enabled on the remote repo.
  if [ -n "${PKG_NAME}" ] && [ -n "${PKG_VERSION}" ]; then
    echo "${PKG_NAME}==${PKG_VERSION}" > /tmp/blocked-pkg.txt
    jf curation-audit --requirements-file=/tmp/blocked-pkg.txt --format=json 2>/dev/null \
      | jq -r '.[0].policies[]? | "  \(.explanation)\n  Recommendation: \(.recommendation)"' \
      || echo "  (curation-audit returned no CVE detail — is pass-through enabled?)"
    rm -f /tmp/blocked-pkg.txt
  fi

  echo "============================================"
  echo "PIPELINE FAILED — SKIPPING REGISTRY PUSH"
  echo "============================================"
  exit 1
fi
