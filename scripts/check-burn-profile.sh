#!/bin/bash
# Fails unless a built binary's values came from PROFILE: it must carry each PART's sha256
# marker of that profile file. engine: engine/build.mjs writes it (only `burn` keeps it, through
# Engine.swift builtProfiles). swift: scripts/profile-swift.sh writes it, and every binary that
# reads a BuildProfile value keeps it. Reads the binary only; never runs it.
#   scripts/check-burn-profile.sh BINARY PROFILE [PART...]   PART: engine or swift (default both)
set -euo pipefail

usage="usage: check-burn-profile.sh BINARY PROFILE [engine|swift]..."
binary="${1:?${usage}}"
profile="${2:?${usage}}"
shift 2
parts=("$@")
(( ${#parts[@]} )) || parts=(engine swift)
[[ -f "${binary}" && -f "${profile}" ]] || { echo "check-burn-profile: no ${binary} or ${profile}" >&2; exit 1; }
digest="$(shasum -a 256 < "${profile}" | cut -d' ' -f1)"
for part in "${parts[@]}"; do
  case "${part}" in engine|swift) ;; *) echo "${usage}" >&2; exit 2 ;; esac
  grep -qaF "burn-profile-${part}-sha256:${digest}" "${binary}" \
    || { echo "check-burn-profile: ${binary}'s ${part} values were not built from ${profile}" >&2; exit 1; }
done
