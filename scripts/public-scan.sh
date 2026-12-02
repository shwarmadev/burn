#!/usr/bin/env bash
# Generic public-readiness scan. Holds no owner names: the owner denylist lives in
# Private/ (Private/scripts/check-private.sh). Findings print as fingerprints only
# ("rule path hash"), never the matched text, so CI logs stay clean. A path that itself
# matches a rule (or holds spaces/control chars) prints as path-sha256:<hash>.
#
#   scripts/public-scan.sh                  fail on any finding not in the baseline
#   scripts/public-scan.sh --strict         fail on any finding at all (publish gate)
#   scripts/public-scan.sh --write-baseline regenerate the baseline from the current tree
#   --baseline FILE   baseline path (default Private/scan-baseline.txt). If it is missing
#                     (a public export has no Private/), the scan runs as --strict.
#   --root DIR        scan every file under DIR with find, never git (an export). Symlinks
#                     are findings. --strict also fails if DIR contains Private/.
# Default root is this repo: tracked files (git ls-files) minus Private/.
# Rules apply to file names and contents. *.png/*.icns are skipped with a printed count
# (the publish gate checks images by hand); every other file is read as raw bytes.
# Exit: 0 clean, 1 findings, 2 usage or read errors (an unreadable file always fails).
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
use_find=0
baseline=""
mode=baseline
while [ $# -gt 0 ]; do
  case "$1" in
    --strict) mode=strict ;;
    --write-baseline) mode=write ;;
    --baseline) baseline="$2"; shift ;;
    --root)
      # Never echo the supplied path: it may itself be identifying.
      root="$(cd "$2" 2>/dev/null && pwd -P)" || { echo "public-scan: --root is not a directory (path withheld)" >&2; exit 2; }
      use_find=1; shift ;;
    *) echo "public-scan: unknown argument" >&2; exit 2 ;;
  esac
  shift
done
baseline="${baseline:-$root/Private/scan-baseline.txt}"
# A relative --baseline means relative to where the script was run, before the cd below.
case "$baseline" in /*) ;; *) baseline="$PWD/$baseline" ;; esac
# Default root that is not its own git checkout (e.g. a plain export) walks with find too.
if [ "$use_find" -eq 0 ] && [ "$(git -C "$root" rev-parse --show-toplevel 2>/dev/null || true)" != "$root" ]; then
  use_find=1
fi
if [ "$mode" = baseline ] && [ ! -f "$baseline" ]; then
  echo "public-scan: no baseline file (no Private/), running as --strict"
  mode=strict
fi
cd "$root"

list="$(mktemp)"
trap 'rm -f "$list"' EXIT
if [ "$use_find" -eq 1 ]; then
  # stderr dropped: find's messages would print paths. Any traversal error fails.
  find . \( -type f -o -type l \) -print0 >"$list" 2>/dev/null || { echo "public-scan: find error (paths withheld), failing" >&2; exit 2; }
  skip_private=0
else
  git ls-files -z >"$list"
  skip_private=1
fi

# Reads the NUL-separated path list, prints "rule shown-path fingerprint" lines.
# Fingerprint = sha256(rule NUL path NUL match) prefix, so every field is unambiguous.
# Exits 3 if any file could not be read.
scan_pl="$(cat <<'PERL'
use strict; use warnings; use Digest::SHA qw(sha256_hex);
my ($list, $skip_private) = @ARGV;
my @rules = (
  ['email',       qr/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/],
  ['ipv4',        qr/[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}/],
  ['home-path',   qr{/Users/[A-Za-z0-9._-]+}],
  # Whole identifier (com.<handle>.<app>...), so a changed suffix changes the fingerprint.
  ['reverse-dns', qr/(?<![A-Za-z0-9.])com\.[A-Za-z0-9-]+\.[A-Za-z0-9_.-]*/],
  ['uuid',        qr/[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}/],
);
# Reserved values that may appear in public code.
sub allowed {
  my ($rule, $m) = @_; my $l = lc $m;
  return $l =~ /\@example\.(com|org|net)$/ if $rule eq 'email';
  if ($rule eq 'ipv4') {
    return 1 if grep { $_ > 255 } split /\./, $m;   # not an address (versions etc.)
    return $m eq '0.0.0.0' || $m =~ /^(127\.|192\.0\.2\.|198\.51\.100\.|203\.0\.113\.)/;
  }
  return $m =~ m{^/Users/(Shared|example|user|username)$} if $rule eq 'home-path';
  if ($rule eq 'reverse-dns') {
    # Conductor's app-support folder, a default place CodexBinaryLocator looks for the Codex CLI
    # (a public third-party app, not an owner identifier). Exact match only.
    return 1 if $l eq 'com.conductor.app';
    return $l =~ /^com\.(apple|example)\./;
  }
  if ($rule eq 'uuid') {
    # Claude Code's public OAuth client ID (ClaudeAPIClient token refresh). It ships in the
    # Claude Code CLI and is no secret; refresh needs it. Exact match only.
    return 1 if $l eq '9d1c250a-e61b-44d9-88ed-5944d1962f5e';
    return $l =~ /^(.)\1{7}-/;   # fakes: aaaaaaaa-0000-4000-8000-000000000001
  }
  return 0;
}
sub hits {
  my ($text) = @_; my @h;
  for my $r (@rules) {
    my ($id, $re) = @$r;
    while ($text =~ /$re/g) { push @h, [$id, $&] unless allowed($id, $&) }
  }
  return @h;
}
sub show {
  my ($p) = @_;
  return $p if $p =~ m{^[A-Za-z0-9._/+-]+$} && !hits($p);
  return 'path-sha256:' . substr(sha256_hex($p), 0, 12);
}
my %out;
sub emit {
  my ($rule, $path, $m) = @_;
  $out{"$rule " . show($path) . ' ' . substr(sha256_hex(join "\0", $rule, $path, $m), 0, 16)} = 1;
}
open my $fh, '<', $list or die "public-scan: cannot read the file list\n";
my @paths = do { local $/ = "\0"; <$fh> };
close $fh;
my ($errors, $skipped) = (0, 0);
for my $p (@paths) {
  $p =~ s/\0\z//;   # strip the NUL terminator
  $p =~ s{^\./}{};
  next if $p eq '' || ($skip_private && $p =~ m{^Private/});
  emit($_->[0], $p, "name:$_->[1]") for hits($p);
  if (-l $p) { my $t = readlink $p; emit('symlink', $p, defined $t ? $t : ''); next }
  if ($p =~ /\.(png|icns)$/i) { $skipped++; next }
  my $data;
  if (open my $f, '<:raw', $p) { local $/; $data = <$f>; close $f }
  if (!defined $data) { $errors++; print STDERR 'public-scan: cannot read ', show($p), "\n"; next }
  emit($_->[0], $p, $_->[1]) for hits($data);
}
print STDERR "public-scan: skipped $skipped image files (*.png, *.icns; checked by hand at publish)\n" if $skipped;
print "$_\n" for sort keys %out;
exit($errors ? 3 : 0);
PERL
)"

findings="$(LC_ALL=C perl -e "$scan_pl" "$list" "$skip_private")" || {
  echo "public-scan: read errors, failing" >&2
  exit 2
}
findings="$(printf '%s\n' "$findings" | sed '/^$/d' | LC_ALL=C sort -u)"
count="$(printf '%s\n' "$findings" | sed '/^$/d' | wc -l | tr -d ' ')"

case "$mode" in
  write)
    mkdir -p "$(dirname "$baseline")"
    { echo "# public-scan baseline: rule path fingerprint. Regenerate with scripts/public-scan.sh --write-baseline."; [ -n "$findings" ] && printf '%s\n' "$findings"; } >"$baseline"
    echo "public-scan: wrote $count fingerprints to the baseline"
    ;;
  strict)
    status=0
    if [ "$use_find" -eq 1 ] && [ -e Private ]; then
      echo "public-scan: tree contains Private/ (strict mode is the publish gate)" >&2
      status=1
    fi
    if [ "$count" -gt 0 ]; then
      printf '%s\n' "$findings"
      echo "public-scan: $count findings (strict mode allows none)" >&2
      status=1
    fi
    [ "$status" -eq 0 ] && echo "public-scan: no findings"
    exit "$status"
    ;;
  baseline)
    known="$(awk '!/^#/ && NF' "$baseline" | LC_ALL=C sort -u)"
    new="$(LC_ALL=C comm -23 <(printf '%s\n' "$findings" | sed '/^$/d') <(printf '%s\n' "$known" | sed '/^$/d'))"
    gone="$(LC_ALL=C comm -13 <(printf '%s\n' "$findings" | sed '/^$/d') <(printf '%s\n' "$known" | sed '/^$/d') | wc -l | tr -d ' ')"
    echo "public-scan: $count findings, $gone baseline entries resolved"
    if [ -n "$new" ]; then
      printf '%s\n' "$new"
      echo "public-scan: $(printf '%s\n' "$new" | wc -l | tr -d ' ') new findings not in the baseline. Fix them; regenerate the baseline only for reviewed, intended values." >&2
      exit 1
    fi
    ;;
esac
