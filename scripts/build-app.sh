#!/bin/bash
# Builds build/Burn.app (release), signed with an Apple Development identity (the original Control app's build-app.sh pattern).
# Never relaunches or kills anything: open the app yourself.
set -euo pipefail
# cd follows only the paths given here, never an exported CDPATH.
unset CDPATH

root="$(cd "$(dirname "$0")/.." && pwd)"
app="${root}/build/Burn.app"
contents="${app}/Contents"
# The build profile: the identifying values this bundle carries. profile/public.json by
# default; the owner's build passes BURN_PROFILE (Private/scripts/build-owner.sh). Keys:
#   infoPlist          the Info.plist to bundle, relative to the profile file, inside this repo
#   bundleIdentifier   that Info.plist's CFBundleIdentifier (checked, so a profile names its identity)
#   controlIdentifier  burn-control's code signing identifier (its Keychain trust)
#   loggerSubsystem, remoteHost
#                      Swift values compiled in (scripts/profile-swift.sh, Sources/BurnProfile)
#   zone, zoneLabel, budgetAud
#                      the engine's and the page's (engine/build.mjs, web/vite.config.ts)
# Any missing, empty, non-string or odd value fails the build: it never falls back to another identity.
# Only an unset BURN_PROFILE means public; a set but empty one fails below.
profile="${BURN_PROFILE-${root}/profile/public.json}"
if [[ "${profile}" != /* || ! -f "${profile}" ]]; then
  echo "build-app: BURN_PROFILE must be an absolute path to a profile file, not '${profile}'" >&2
  exit 1
fi
# A non-empty string at key $2 of plist/JSON file $1, with no control characters. plutil ends
# the value with one newline; the x keeps $(...) from stripping any newline of the value's own.
string_value() {
  local value
  value="$(plutil -extract "$2" raw -expect string -o - "$1" && printf x)" \
    || { echo "build-app: $1 has no string $2" >&2; exit 1; }
  value="${value%$'\n'x}"
  [[ -n "${value}" && "${value}" != *[[:cntrl:]]* ]] \
    || { echo "build-app: $1 has no plain string $2" >&2; exit 1; }
  printf '%s' "${value}"
}
# Reverse-DNS identifier: lowercase letters, digits, hyphens and dots, starting with a letter.
reverse_dns() {
  case "$2" in
    [abcdefghijklmnopqrstuvwxyz]*.*[abcdefghijklmnopqrstuvwxyz0123456789]) ;;
    *) echo "build-app: $1 must be a reverse-DNS identifier, not '$2'" >&2; exit 1 ;;
  esac
  case "$2" in
    *[!abcdefghijklmnopqrstuvwxyz0123456789.-]*|*..*|*.-*|*-.*)
      echo "build-app: $1 must be a reverse-DNS identifier, not '$2'" >&2; exit 1 ;;
  esac
}
# Paths are resolved with cd -P and read from $PWD, never through $(...), which would strip
# trailing newlines from a folder name.
plist_name="$(string_value "${profile}" infoPlist)"
[[ "${plist_name}" == */* ]] && plist_folder="${plist_name%/*}" || plist_folder=.
caller="${PWD}"
cd -P -- "${root}" || exit 1
real_root="${PWD}"
cd -P -- "${profile%/*}" && cd -P -- "${plist_folder}" \
  || { echo "build-app: no folder for infoPlist '${plist_name}'" >&2; exit 1; }
info_plist="${PWD}/${plist_name##*/}"
cd -- "${caller}"
[[ "${info_plist}" == "${real_root}/"* && -f "${info_plist}" && ! -L "${info_plist}" ]] \
  || { echo "build-app: infoPlist must be a file inside ${real_root}, not '${info_plist}'" >&2; exit 1; }
# A bundle's Info.plist must be XML (plutil would also accept JSON, which macOS rejects).
[[ "$(head -c 5 "${info_plist}")" == "<?xml" ]] && plutil -lint -s "${info_plist}" \
  || { echo "build-app: ${info_plist} is not an XML property list" >&2; exit 1; }
bundle_identifier="$(string_value "${profile}" bundleIdentifier)"
reverse_dns bundleIdentifier "${bundle_identifier}"
[[ "$(string_value "${info_plist}" CFBundleIdentifier)" == "${bundle_identifier}" ]] \
  || { echo "build-app: ${info_plist} is not bundle ${bundle_identifier}" >&2; exit 1; }
control_identifier="$(string_value "${profile}" controlIdentifier)"
reverse_dns controlIdentifier "${control_identifier}"

# burn-control to bundle: the root package's (default), or BURN_CONTROL_BINARY, an absolute
# path to a burn-control built elsewhere. Signed the same way either way.
control_binary="${BURN_CONTROL_BINARY:-}"
if [[ -n "${control_binary}" && ( "${control_binary}" != /* || ! -f "${control_binary}" || ! -x "${control_binary}" ) ]]; then
  echo "build-app: BURN_CONTROL_BINARY must be an absolute path to an executable file, not '${control_binary}'" >&2
  exit 1
fi

identity="${BURN_SIGNING_IDENTITY:-}"
if [[ -z "${identity}" ]]; then
  identities="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p')"
  # burn-control must be signed with the certificate Control was signed with (Keychain
  # trust), so never guess between several.
  if [[ "$(printf '%s\n' "${identities}" | grep -c .)" -gt 1 ]]; then
    printf '%s\n' "Several Apple Development identities; set BURN_SIGNING_IDENTITY to the one the original Control app uses:" "${identities}" >&2
    exit 1
  fi
  identity="${identities}"
fi
if [[ -z "${identity}" ]]; then
  printf '%s\n' "Burn needs an Apple Development signing identity" >&2
  exit 1
fi

# The engine: Factory's pace logic (engine/factory) bundled for JavaScriptCore into Sources/BurnCore/EngineJS.swift.
(cd "${root}/engine" && npm ci --silent && BURN_PROFILE="${profile}" node build.mjs)

# The page: Factory's usage chip and page (web/factory) built into one HTML file.
(cd "${root}/web" && npm ci --silent && BURN_PROFILE="${profile}" npm run build --silent)

# The profile's Swift values, regenerated on every build so a file written for another profile
# is never compiled. Every swift build passes the flag that compiles it (BuildProfile.swift).
"${root}/scripts/profile-swift.sh" "${profile}"
profile_swift=(-Xswiftc -DBURN_PROFILE_GENERATED)
swift build --package-path "${root}" --configuration release "${profile_swift[@]}" --product BurnApp
# The account service and its Claude helper.
[[ -n "${control_binary}" ]] || swift build --package-path "${root}" --configuration release "${profile_swift[@]}" --product burn-control
swift build --package-path "${root}" --configuration release "${profile_swift[@]}" --product burn-claude
bin="$(swift build --package-path "${root}" --configuration release --show-bin-path)"
control_binary="${control_binary:-${bin}/burn-control}"

rm -rf "${app}"
mkdir -p "${contents}/MacOS" "${contents}/Resources"
cp "${info_plist}" "${contents}/Info.plist"
# Check the copy that gets signed, not only the source checked above.
[[ "$(string_value "${contents}/Info.plist" CFBundleIdentifier)" == "${bundle_identifier}" ]] \
  || { echo "build-app: the bundled Info.plist is not bundle ${bundle_identifier}" >&2; exit 1; }
cp "${bin}/BurnApp" "${contents}/MacOS/BurnApp"
chmod 0755 "${contents}/MacOS/BurnApp"
cp "${root}/web/dist/index.html" "${contents}/Resources/index.html"
# The helpers sit in MacOS so Bundle.main is Burn.app, where Control's code looks for
# open_chrome_incognito (the sign-in browser).
cp "${control_binary}" "${contents}/MacOS/burn-control"
chmod 0755 "${contents}/MacOS/burn-control"
# The bundled copy is the binary chosen above, byte for byte, before signing changes it.
control_digest="$(shasum -a 256 < "${control_binary}" | cut -d' ' -f1)"
if [[ "$(shasum -a 256 < "${contents}/MacOS/burn-control" | cut -d' ' -f1)" != "${control_digest}" ]]; then
  echo "build-app: the bundled burn-control does not match ${control_binary}" >&2
  exit 1
fi
cp "${bin}/burn-claude" "${contents}/MacOS/burn-claude"
chmod 0755 "${contents}/MacOS/burn-claude"
cp "${root}/App/open_chrome_incognito" "${contents}/Resources/open_chrome_incognito"
chmod 0755 "${contents}/Resources/open_chrome_incognito"
# Each bundled binary must carry this profile's Swift marker (BuildProfile.swift), checked on the copies that get
# signed: another build rewriting Generated.swift mid-build would leave its own profile's values and marker instead.
for binary in BurnApp burn-control burn-claude; do
  "${root}/scripts/check-burn-profile.sh" "${contents}/MacOS/${binary}" "${profile}" swift
done

xattr -cr "${app}"
# burn-control signs with the profile's identifier and this certificate. The owner profile
# keeps Control's, so the Keychain items Control was allowed to read stay readable
# with no prompts. The Claude helper, burn-claude, is signed as its file name.
codesign --force --options runtime --timestamp=none --identifier "${control_identifier}" --sign "${identity}" "${contents}/MacOS/burn-control"
codesign --force --options runtime --timestamp=none --identifier burn-claude --sign "${identity}" "${contents}/MacOS/burn-claude"
codesign --force --options runtime --timestamp=none --sign "${identity}" "${app}"
codesign --verify --deep --strict --verbose=2 "${app}"
printf '%s\n' "burn-control sha256 ${control_digest} (before signing), from ${control_binary}" "Signed with ${identity}" "${app}"
