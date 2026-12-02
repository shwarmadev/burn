#!/bin/bash
# Installs the box's sampler: `burn sampler --peer <laptop>` as a user LaunchAgent (dev.burn.sampler), kept alive, and
# retires the old dev.burn.tokens-agent. Run on the box. Writes only ~/Library/Application Support/Burn/burn (the CLI)
# and ~/Library/LaunchAgents/dev.burn.sampler.plist; the sampler then writes Burn/burn.db, engine.log and report.json.
# It reads ~/.claude/projects, ~/.codex, Control's caches and Claude logins and the Claude CLI's keychain login
# (in place, never refreshed), and the laptop's `burn reader` over ssh. Rerun to update: it restarts only this agent.
# Refuses to replace an installed `burn` built from another build profile (or before profiles), so a rerun never swaps
# its zone, budget and values: install with that profile instead, or pass --replace-profile.
#   scripts/install-sampler.sh <laptop ssh host> [--replace-profile]
set -euo pipefail

usage="usage: install-sampler.sh <laptop ssh host> [--replace-profile]"
peer="${1:?${usage}}"
replace="${2-}"
[[ $# -le 2 && ( -z "${replace}" || "${replace}" == --replace-profile ) ]] || { echo "${usage}" >&2; exit 2; }
root="$(cd "$(dirname "$0")/.." && pwd)"
label="dev.burn.sampler"
data="${HOME}/Library/Application Support/Burn"
plist="${HOME}/Library/LaunchAgents/${label}.plist"
uid="$(id -u)"

# The engine bundle (Sources/BurnCore/EngineJS.swift, git-ignored) that BurnCore compiles in.
# The build profile (scripts/build-app.sh): BURN_PROFILE, an absolute path, or when unset the public profile. It sets
# the engine's zone and budget and the Swift values, both regenerated here. A set but empty one fails.
profile="${BURN_PROFILE-${root}/profile/public.json}"
(cd "${root}/engine" && npm ci --silent && BURN_PROFILE="${profile}" node build.mjs)
"${root}/scripts/profile-swift.sh" "${profile}"
swift build --package-path "${root}" --configuration release -Xswiftc -DBURN_PROFILE_GENERATED --product burn
bin="$(swift build --package-path "${root}" --configuration release --show-bin-path)"

# A copy beside the installed burn, checked and later renamed into place, so what is installed is what was checked
# (another build can replace ${bin}/burn at any time). Refuses a copy whose engine or Swift values came from another
# profile, and an installed burn from another profile, before anything is stopped or replaced.
mkdir -p "${data}" "${HOME}/Library/LaunchAgents"
new="$(mktemp "${data}/burn.new.XXXXXX")"
trap 'rm -f "${new}"' EXIT
cp "${bin}/burn" "${new}"
"${root}/scripts/check-burn-profile.sh" "${new}" "${profile}"
if [[ -e "${data}/burn" && -z "${replace}" ]] && ! "${root}/scripts/check-burn-profile.sh" "${data}/burn" "${profile}" 2>/dev/null; then
  printf '%s\n' "${data}/burn was built from another build profile (or before profiles); this would replace its zone," \
    "budget and values with ${profile}'s. Install with the profile it was built from (BURN_PROFILE, or a wrapper that sets" \
    "it, such as Private/scripts/install-burn-*.sh where a checkout has one), or rerun with --replace-profile." >&2
  exit 1
fi

# bootout returns before the job is gone, and bootstrap then fails (5: Input/output error).
stop() {
  launchctl bootout "gui/${uid}/$1" 2>/dev/null || true
  for _ in $(seq 1 20); do launchctl print "gui/${uid}/$1" >/dev/null 2>&1 || break; sleep 0.5; done
}
stop dev.burn.tokens-agent
rm -f "${HOME}/Library/LaunchAgents/dev.burn.tokens-agent.plist"
stop "${label}"

chmod 0755 "${new}"
mv -f "${new}" "${data}/burn"

cat > "${plist}" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${label}</string>
  <key>ProgramArguments</key><array><string>${data}/burn</string><string>sampler</string><string>--peer</string><string>${peer}</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>60</integer>
  <key>ProcessType</key><string>Background</string>
  <key>LowPriorityIO</key><true/>
  <key>StandardErrorPath</key><string>${data}/sampler.log</string>
</dict>
</plist>
PLIST

launchctl bootstrap "gui/${uid}" "${plist}"
printf '%s\n' "Installed ${label}: ${data}/burn sampler --peer ${peer}"
