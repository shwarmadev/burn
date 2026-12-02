#!/bin/bash
# Installs the laptop's reader from the box: builds `burn`, copies it to the laptop over ssh and runs `burn reader` there
# as a user LaunchAgent (dev.burn.reader), kept alive. Writes only the laptop's ~/Library/Application Support/Burn/burn
# and ~/Library/LaunchAgents/dev.burn.reader.plist; the reader then writes Burn/tokens.json and Burn/readings.json
# (times, US$ and usage numbers; never a token). It reads the laptop's ~/.claude/projects, ~/.codex and
# Control's caches and Claude logins (in place, never refreshed), and never its keychain. Rerun to update.
# Refuses to replace the laptop's `burn` if it was built from another build profile (or before profiles), so a rerun
# never swaps its zone, budget and values: install with that profile instead, or pass --replace-profile.
#   scripts/install-reader.sh <laptop ssh host> [--replace-profile]
set -euo pipefail

usage="usage: install-reader.sh <laptop ssh host> [--replace-profile]"
host="${1:?${usage}}"
replace="${2-}"
[[ $# -le 2 && ( -z "${replace}" || "${replace}" == --replace-profile ) ]] || { echo "${usage}" >&2; exit 2; }
root="$(cd "$(dirname "$0")/.." && pwd)"
label="dev.burn.reader"
ssh=(ssh -o BatchMode=yes "${host}")

# The build profile (scripts/build-app.sh): BURN_PROFILE, an absolute path, or when unset the public profile. It sets
# the engine's zone and budget and the Swift values, both regenerated here. A set but empty one fails.
profile="${BURN_PROFILE-${root}/profile/public.json}"
(cd "${root}/engine" && npm ci --silent && BURN_PROFILE="${profile}" node build.mjs)
"${root}/scripts/profile-swift.sh" "${profile}"
swift build --package-path "${root}" --configuration release -Xswiftc -DBURN_PROFILE_GENERATED --product burn
bin="$(swift build --package-path "${root}" --configuration release --show-bin-path)"

# The copy on the laptop is what gets checked and then renamed into place, so what is installed is what was checked
# (another build can replace ${bin}/burn at any time). The laptop refuses a copy whose engine or Swift values came from
# another profile (scripts/check-burn-profile.sh's markers), and an installed burn from another profile, before it stops
# or replaces anything. Arguments cross ssh as one space-joined string, so none may be empty or hold a space.
digest="$(shasum -a 256 < "${profile}" | cut -d' ' -f1)"
new="burn.new.$$.${RANDOM}"
"${ssh[@]}" 'mkdir -p "Library/Application Support/Burn" Library/LaunchAgents'
scp -q -o BatchMode=yes "${bin}/burn" "${host}:Library/Application Support/Burn/${new}"
status=0
"${ssh[@]}" bash -s -- "${label}" "${digest}" "${new}" "${replace:-keep-profile}" <<'REMOTE' || status=$?
set -euo pipefail
label="$1"
digest="$2"
data="${HOME}/Library/Application Support/Burn"
new="${data}/$3"
replace="$4"
plist="${HOME}/Library/LaunchAgents/${label}.plist"
uid="$(id -u)"
trap 'rm -f "${new}"' EXIT
carries() { grep -qaF "burn-profile-engine-sha256:${digest}" "$1" && grep -qaF "burn-profile-swift-sha256:${digest}" "$1"; }
carries "${new}" || { printf '%s\n' "The copied burn was not built from this build profile." >&2; exit 1; }
[[ ! -e "${data}/burn" || "${replace}" == --replace-profile ]] || carries "${data}/burn" || exit 3
launchctl bootout "gui/${uid}/${label}" 2>/dev/null || true
for _ in $(seq 1 20); do launchctl print "gui/${uid}/${label}" >/dev/null 2>&1 || break; sleep 0.5; done
chmod 0755 "${new}"
mv -f "${new}" "${data}/burn"
cat > "${plist}" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${label}</string>
  <key>ProgramArguments</key><array><string>${data}/burn</string><string>reader</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>60</integer>
  <key>ProcessType</key><string>Background</string>
  <key>LowPriorityIO</key><true/>
  <key>StandardErrorPath</key><string>${data}/reader.log</string>
</dict>
</plist>
PLIST
launchctl bootstrap "gui/${uid}" "${plist}"
printf '%s\n' "Installed ${label}: ${data}/burn reader"
REMOTE
if (( status == 3 )); then
  printf '%s\n' "${host}'s burn was built from another build profile (or before profiles); this would replace its zone," \
    "budget and values with ${profile}'s. Install with the profile it was built from (BURN_PROFILE, or a wrapper that sets" \
    "it, such as Private/scripts/install-burn-*.sh where a checkout has one), or rerun with --replace-profile." >&2
fi
exit "${status}"
