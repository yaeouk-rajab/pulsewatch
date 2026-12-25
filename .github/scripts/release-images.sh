#!/usr/bin/env bash
# Promotes the images CI published for a commit to a version tag. Nothing is
# rebuilt: the version tag points at the digest that passed the pipeline.
#
# Usage:
#   release-images.sh resolve <version> <commit-sha>
#       Finds both images for the commit, and fails if either is missing or if
#       the version tag already points somewhere else. Prints name=digest lines.
#   release-images.sh tag <version> <backend-digest> <frontend-digest>
#
# IMAGE_PREFIX (required) is the registry path, e.g. ghcr.io/some-owner.
set -euo pipefail

: "${IMAGE_PREFIX:?IMAGE_PREFIX is required}"
command="${1:?resolve or tag}"
version="${2:?version required}"
[[ "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] ||
  { echo "not a version tag (vX.Y.Z): ${version}" >&2; exit 1; }

# Prints the digest, or nothing when the tag does not exist. Any other registry
# error fails, so an outage is never mistaken for a free version tag.
digest_of() {
  local out
  if out="$(docker buildx imagetools inspect "$1" --format '{{.Manifest.Digest}}' 2>&1)"; then
    echo "${out}"
  elif ! grep -qiE 'not found|manifest unknown' <<<"${out}"; then
    echo "could not read $1: ${out}" >&2
    return 1
  fi
}

case "${command}" in
  resolve)
    sha="${3:?commit sha required}"
    lines=()
    for name in backend frontend; do
      image="${IMAGE_PREFIX}/pulsewatch-${name}"
      digest="$(digest_of "${image}:${sha}")"
      [ -n "${digest}" ] || {
        echo "no ${image}:${sha}. Tag a commit on main after its CI run has published images." >&2
        exit 1
      }
      existing="$(digest_of "${image}:${version}")"
      [ -z "${existing}" ] || [ "${existing}" = "${digest}" ] || {
        echo "${image}:${version} already exists as ${existing}; versions are never moved." >&2
        exit 1
      }
      lines+=("${name}=${digest}")
    done
    printf '%s\n' "${lines[@]}"
    ;;
  tag)
    for pair in "backend ${3:?backend digest required}" "frontend ${4:?frontend digest required}"; do
      read -r name digest <<<"${pair}"
      image="${IMAGE_PREFIX}/pulsewatch-${name}"
      docker buildx imagetools create --prefer-index=false --tag "${image}:${version}" "${image}@${digest}"
      [ "$(digest_of "${image}:${version}")" = "${digest}" ] ||
        { echo "${image}:${version} does not match ${digest}" >&2; exit 1; }
    done
    ;;
  *)
    echo "unknown command: ${command}" >&2
    exit 1
    ;;
esac
