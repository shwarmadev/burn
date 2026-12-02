#!/bin/bash
# Runs Burn's account service: `burn-control run` as a user LaunchAgent (dev.burn.control),
# kept alive. Needs ~/Applications/Burn.app built by build-app.sh (it carries burn-control).
#
#   install-control.sh [--automatic-resets]
#   install-control.sh --uninstall           rollback: stop and remove the agent
#
# --automatic-resets: let the service spend Codex reset credits on its own.
#
# Writes only ~/Library/LaunchAgents/dev.burn.control.plist; the service then uses its files in
# ~/Library/Application Support/claude-plan-watch and Burn/control for requests and status.
# Run `burn-control authorize` once at the Mac if Codex Keychain reads prompt.
set -euo pipefail

label="dev.burn.control"
app="${HOME}/Applications/Burn.app"
binary="${app}/Contents/MacOS/burn-control"
plist="${HOME}/Library/LaunchAgents/${label}.plist"
log="${HOME}/Library/Logs/burn-control.log"
uid="$(id -u)"

loaded() { launchctl print "gui/${uid}/${label}" >/dev/null 2>&1; }

# A running request, switch, sign-in, Claude preparation or host update would be killed
# mid-way, as replacing the app would. The service rewrites status.json every second.
busy() {
  loaded && [[ "$(plutil -extract busy raw -o - "${HOME}/Library/Application Support/Burn/control/status.json" 2>/dev/null)" == true ]]
}

# bootout returns before the job is gone, and bootstrap then fails (5: Input/output error).
stop() {
  if busy; then
    printf '%s\n' "burn-control is mid-action (a switch, sign-in, Claude preparation or host update). Wait a minute, then rerun." \
      "To stop it anyway: launchctl bootout gui/${uid}/${label}" >&2
    exit 1
  fi
  launchctl bootout "gui/${uid}/${label}" 2>/dev/null || true
  for _ in $(seq 1 40); do loaded || return 0; sleep 0.5; done
  printf '%s\n' "${label} is still loaded after 20s; nothing changed. Try again." >&2
  exit 1
}

resets=0
for argument in "$@"; do
  case "${argument}" in
    --uninstall)
      stop
      rm -f "${plist}"
      printf '%s\n' "Removed ${label}."
      exit 0
      ;;
    --automatic-resets) resets=1 ;;
    *) printf '%s\n' "usage: install-control.sh [--automatic-resets] | --uninstall" >&2; exit 2 ;;
  esac
done

if [[ ! -x "${binary}" ]]; then
  printf '%s\n' "No ${binary}. Build with scripts/build-app.sh and copy build/Burn.app to ${app}." >&2
  exit 1
fi
codesign --verify --strict "${binary}"

arguments="<string>run</string>"
[[ "${resets}" == 1 ]] && arguments="${arguments}<string>--automatic-resets</string>"

# On any failure, take the agent back out, so a later login cannot start a half-installed agent.
failed() {
  launchctl bootout "gui/${uid}/${label}" 2>/dev/null || true
  rm -f "${plist}"
  sleep 1
  if loaded; then
    printf '%s\n' "Install failed and ${label} is still loaded. Run: launchctl bootout gui/${uid}/${label}" >&2
  else
    printf '%s\n' "Not installed." >&2
  fi
}

stop
trap failed ERR
mkdir -p "${HOME}/Library/LaunchAgents" "${HOME}/Library/Logs"
cat > "${plist}" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${label}</string>
  <key>ProgramArguments</key><array><string>${binary}</string>${arguments}</array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <!-- A failed start (another copy still holding the lock) retries a minute later. -->
  <key>ThrottleInterval</key><integer>60</integer>
  <!-- Sign-in opens a browser and notifications post in the login session. -->
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>StandardOutPath</key><string>${log}</string>
  <key>StandardErrorPath</key><string>${log}</string>
</dict>
</plist>
PLIST
plutil -lint "${plist}" >/dev/null
launchctl bootstrap "gui/${uid}" "${plist}"
trap - ERR
printf '%s\n' "Installed ${label}." "Check: ${binary} status" "Log: ${log}"
