#!/bin/bash
#
# Shared helper, sourced by setup.sh and docker-build.sh.
#
# require_curated_config fails the build when the curated JFrog configuration
# is missing, empty, still a <placeholder>, or malformed. The publishable CI
# build has no fallback index: without valid curated configuration it stops
# here, before `docker build` runs, and nothing is pushed.
#
# Values are never echoed; only the names of the bad variables are reported.

require_curated_config() {
  local errors=0 name value

  for name in JFROG_HOST JFROG_REPO JFROG_USER JFROG_TOKEN; do
    value="${!name:-}"
    if [ -z "$value" ]; then
      echo "CONFIG ERROR: ${name} is unset or empty" >&2
      errors=1
    elif [[ "$value" == \<* ]]; then
      echo "CONFIG ERROR: ${name} is still a placeholder" >&2
      errors=1
    fi
  done

  # Host name with an optional port; no scheme, path, or credentials.
  if [ -n "${JFROG_HOST:-}" ] && [[ "${JFROG_HOST}" != \<* ]] \
     && ! [[ "${JFROG_HOST}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?$ ]]; then
    echo "CONFIG ERROR: JFROG_HOST must be a bare host name (e.g. yourcompany.jfrog.io)" >&2
    errors=1
  fi

  # Artifactory repository key.
  if [ -n "${JFROG_REPO:-}" ] && [[ "${JFROG_REPO}" != \<* ]] \
     && ! [[ "${JFROG_REPO}" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "CONFIG ERROR: JFROG_REPO must be a repository key (letters, digits, . _ -)" >&2
    errors=1
  fi

  if [ "$errors" -ne 0 ]; then
    echo "============================================" >&2
    echo "CURATED CONFIGURATION MISSING OR INVALID" >&2
    echo "Refusing to build without the curated JFrog index." >&2
    echo "============================================" >&2
    return 1
  fi
}

# Percent-encode a value for use in the userinfo part of a URL.
uri_encode() {
  jq -rn --arg v "$1" '$v | @uri'
}

# Strip credentials from any URL in a stream (defense in depth for logs).
redact_urls() {
  sed -u -E 's#(https?://)[^/@[:space:]]+@#\1***@#g'
}
