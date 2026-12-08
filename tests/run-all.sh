#!/bin/bash
# One command for every stability check in this repo -- the gate a commit has
# to pass. Runs the three test suites and the two source audits, checks the
# manifest against the served files, and compares the sync dry-run's CWA
# request counts against the committed baseline.
#
#   bash tests/run-all.sh                    # exit 0 = everything green
#   bash tests/run-all.sh --update-baseline  # also rewrite baseline.txt
#   bash tests/run-all.sh --no-device        # skip the on-Kindle and live-sync suites, loudly
#
# The update-check suite needs KOReader's own luajit. With a local KOReader
# Linux install present it runs there; otherwise ON THE KINDLE over ssh. If
# neither is available it cannot run at all, and that is reported as SKIPPED,
# not FAIL -- a suite that goes red every time the reader sleeps
# is a suite people learn to ignore. SKIPPED is still not green: the default
# exits non-zero so a partial pass is never mistaken for a pass. --no-device
# makes that skip deliberate for a local-only iteration loop, and says so in
# the final line.
#
# Parses each suite's OUTPUT rather than trusting its exit status:
# update-check/run.sh has been seen to exit 0 with three failures printed
# (its harness loop swallows the status), so "=== 0 failure(s)" is the
# contract here, not $?. The matcher suite is parsed the same way for
# consistency.
#
# Needs what the suites need: docker, sops with the homeserver key, CWA on
# :8083 and the calibre library, for the dry-run. Without those the dry-run
# fails and so does this -- a partial pass is not a pass.
set -uo pipefail
cd "$(dirname "$0")/.."
# The desktop-KOReader suites need a display. A non-interactive shell (cron,
# an SSH session, a Claude session) has none, and the X server refuses it
# without the session's auth cookie ("Authorization required", then SDL
# segfaults and the suites report "inspector never answered"). The GNOME
# session's Wayland socket needs no cookie, so use it when nothing is set.
if [ -z "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ] && [ -S "/run/user/$(id -u)/wayland-0" ]; then
  export XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(id -u)} WAYLAND_DISPLAY=wayland-0 SDL_VIDEODRIVER=wayland
fi
UPDATE=0; NODEV=0
for a in "$@"; do
  case "$a" in
    --update-baseline) UPDATE=1 ;;
    --no-device)       NODEV=1 ;;
    *) echo "unknown flag: $a" >&2; exit 2 ;;
  esac
done
BASE=tests/sync-dry-run/baseline.txt
DEV=kindle
fail=0; skipped=""

section() { printf '\n== %s\n' "$1"; }

section "matcher regression cases"
out=$(bash tests/run-matcher-tests.sh 2>&1)
if echo "$out" | grep -q "=== 0 failure(s)"; then echo "PASS"
else echo "$out" | grep -E "^FAIL|failure\(s\)|anchor not found"; echo "FAIL"; fail=1; fi

section "manifest matches served files"
python3 tests/check-manifest.py || fail=1

section "Trapper audits"
python3 tests/audit-trapper.py || fail=1

section "Globals audit (no function reads a local declared below it, no stray global writes)"
out=$(bash tests/audit-globals.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') file(s)"
elif [ $rc -eq 3 ]; then echo "SKIPPED  globals audit (no local KOReader)"; skipped="${skipped:+$skipped, }audit-globals"
else echo "$out" | grep -vE '^PASS'; echo "FAIL"; fail=1; fi

section "Hardcover matching (offline, real captured API responses)"
out=$(bash tests/hardcover-match/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') cases, and the search is still ONE round trip"
elif [ $rc -eq 3 ]; then echo "SKIPPED  hardcover-match (no local KOReader)"; skipped="${skipped:+$skipped, }hardcover-match"
else echo "$out" | grep -E '^FAIL'; echo "FAIL"; fail=1; fi

section "Hardcover queue (no self-racing, flushes on reconnect)"
out=$(bash tests/hardcover-queue/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  hardcover-queue (no local KOReader)"; skipped="${skipped:+$skipped, }hardcover-queue"
else echo "$out" | grep -E '^FAIL'; echo "FAIL"; fail=1; fi

section "Hardcover confirm dialog (instant, and tap-proof)"
out=$(bash tests/hardcover-confirm/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks, prefetched match costs no network"
elif [ $rc -eq 3 ]; then echo "SKIPPED  hardcover-confirm (no local KOReader)"; skipped="${skipped:+$skipped, }hardcover-confirm"
else echo "$out" | grep -E '^FAIL'; echo "FAIL"; fail=1; fi

section "Fingerprint refresh (a book replaced by CWA's copy gets a new KOReader fingerprint)"
out=$(bash tests/fingerprint-refresh/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks, real DocSettings + partialMD5"
elif [ $rc -eq 3 ]; then echo "SKIPPED  fingerprint-refresh (no local KOReader)"; skipped="${skipped:+$skipped, }fingerprint-refresh"
else echo "$out" | grep -E '^FAIL|rror'; echo "FAIL"; fail=1; fi

section "Readest sleep push (the reading position leaves before the Kindle sleeps)"
out=$(bash tests/readest-sleep-push/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks, $(echo "$out" | grep -q 'real Readest' && echo 'real Readest pushBookConfig' || echo 'stand-in (Readest plugin not installed locally)')"
elif [ $rc -eq 3 ]; then echo "SKIPPED  readest-sleep-push (no local KOReader)"; skipped="${skipped:+$skipped, }readest-sleep-push"
else echo "$out" | grep -E '^FAIL|rror'; echo "FAIL"; fail=1; fi

section "Anna's Archive direct (real page parsed, sign-in cookie, bot check vs parked vs bad key, domain failover)"
out=$(bash tests/annas-direct/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  annas-direct (no local KOReader)"; skipped="${skipped:+$skipped, }annas-direct"
else echo "$out" | grep -E '^FAIL|rror'; echo "FAIL"; fail=1; fi

section "Companion plugins (verified zip, prefix stripped, parse-checked, .prev kept, rollback)"
out=$(bash tests/companions/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  companions (no local KOReader or zip)"; skipped="${skipped:+$skipped, }companions"
else echo "$out" | grep -E '^FAIL|rror'; echo "FAIL"; fail=1; fi

section "Book sources (Z-Library through its plugin; order, on/off, stop-first; a changed plugin degrades)"
out=$(bash tests/sources/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  sources (no local KOReader)"; skipped="${skipped:+$skipped, }sources"
else echo "$out" | grep -E '^FAIL|rror'; echo "FAIL"; fail=1; fi

section "Release matching (real Z-Library answers: the book itself first; stop at the source that has it)"
out=$(bash tests/release-match/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  release-match (no local KOReader)"; skipped="${skipped:+$skipped, }release-match"
else echo "$out" | grep -E '^FAIL|rror'; echo "FAIL"; fail=1; fi

section "Clipboard receiver comes back when its port is still held (real sockets)"
out=$(bash tests/clipboard-retry/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  clipboard-retry (no local KOReader)"; skipped="${skipped:+$skipped, }clipboard-retry"
else echo "$out" | grep -E '^FAIL|rror'; echo "FAIL"; fail=1; fi

section "Phone receiver runs only while a code needs it (not started by books or wakes; stops when codes run out)"
out=$(bash tests/phone-receiver-on-demand/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  phone-receiver-on-demand (no local KOReader)"; skipped="${skipped:+$skipped, }phone-receiver-on-demand"
else echo "$out" | grep -E '^FAIL|rror'; echo "FAIL"; fail=1; fi

section "Series from Calibre-Web into KOReader's record of a downloaded book (real DocSettings and crengine)"
out=$(bash tests/server-metadata/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  server-metadata (no local KOReader)"; skipped="${skipped:+$skipped, }server-metadata"
else echo "$out" | grep -E '^FAIL|rror'; echo "FAIL"; fail=1; fi

section "Devices in step through Readest (statistics up/down, library uploads and downloads, throttle, storage full)"
out=$(bash tests/readest-sync/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  readest-sync (no local KOReader)"; skipped="${skipped:+$skipped, }readest-sync"
else echo "$out" | grep -E '^FAIL|rror'; echo "FAIL"; fail=1; fi

section "Readest still has every function Bookbridge calls (real Readest sources, names only)"
out=$(bash tests/readest-compat/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  readest-compat (no Readest copy or no local KOReader)"; skipped="${skipped:+$skipped, }readest-compat"
else echo "$out" | grep -E '^FAIL|rror'; echo "FAIL"; fail=1; fi

section "A book read goes up to Readest without stopping a page turn (after the page is drawn; cover from the open book)"
out=$(bash tests/readest-auto-upload/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  readest-auto-upload (no local KOReader)"; skipped="${skipped:+$skipped, }readest-auto-upload"
else echo "$out" | grep -E '^FAIL|rror'; echo "FAIL"; fail=1; fi

section "Set up another device without a server (PAIR: sealed settings served once by the reader, legacy relay codes)"
out=$(bash tests/pairing/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  pairing (no local KOReader)"; skipped="${skipped:+$skipped, }pairing"
else echo "$out" | grep -E '^FAIL|rror'; echo "FAIL"; fail=1; fi

section "Set up another device, two desktop readers end to end (needs a display)"
out=$(bash tests/pairing-e2e/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  pairing-e2e (no display or local KOReader)"; skipped="${skipped:+$skipped, }pairing-e2e"
else echo "$out" | grep -E '^FAIL|rror'; echo "FAIL"; fail=1; fi

section "Status & setup screen (every part's state and its fix)"
out=$(bash tests/status-screen/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  status-screen (no local KOReader)"; skipped="${skipped:+$skipped, }status-screen"
else echo "$out" | grep -E '^FAIL|rror'; echo "FAIL"; fail=1; fi

section "Calibre-Web auth stop (a wrong password ends a sync after one request)"
out=$(bash tests/cwa-auth-stop/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks, real doSyncLibrary + doCwaRequest vs a refusing server"
else echo "$out" | grep -E '^FAIL|rror'; echo "FAIL"; fail=1; fi

section "Settings save (no blank confirmation box)"
out=$(bash tests/settings-save/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  settings-save (no local KOReader)"; skipped="${skipped:+$skipped, }settings-save"
else echo "$out" | grep -E '^FAIL'; echo "FAIL"; fail=1; fi

section "Shelfmark login refusal (not re-sent in the background)"
out=$(bash tests/shelfmark-auth/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  shelfmark-auth (no local KOReader)"; skipped="${skipped:+$skipped, }shelfmark-auth"
else echo "$out" | grep -E '^FAIL|attempt to|rror'; echo "FAIL"; fail=1; fi

section "Send to Calibre-Web (asks before re-sending an already-uploaded book)"
out=$(bash tests/send-to-cwa/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  send-to-cwa (no local KOReader)"; skipped="${skipped:+$skipped, }send-to-cwa"
else echo "$out" | grep -E '^FAIL|attempt to|rror'; echo "FAIL"; fail=1; fi

section "Rename prompt (once per session, not every book open)"
out=$(bash tests/rename-once/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  rename-once (no local KOReader)"; skipped="${skipped:+$skipped, }rename-once"
else echo "$out" | grep -E '^FAIL|attempt to|rror'; echo "FAIL"; fail=1; fi

section "Suggest match (stops at the first refusal)"
out=$(bash tests/suggest-match-stop/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  suggest-match-stop (no local KOReader)"; skipped="${skipped:+$skipped, }suggest-match-stop"
else echo "$out" | grep -E '^FAIL|attempt to|rror'; echo "FAIL"; fail=1; fi

section "Ready-to-read watch (failed deliveries reported once, then dropped)"
out=$(bash tests/request-watch/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  request-watch (no local KOReader)"; skipped="${skipped:+$skipped, }request-watch"
else echo "$out" | grep -E '^FAIL|attempt to|rror'; echo "FAIL"; fail=1; fi

section "ISBN hints (deleted books pruned, unmounted folders kept)"
out=$(bash tests/isbn-hints/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  isbn-hints (no local KOReader)"; skipped="${skipped:+$skipped, }isbn-hints"
else echo "$out" | grep -E '^FAIL|attempt to|rror'; echo "FAIL"; fail=1; fi

section "Anna's search timeout (a slow service's answer still arrives)"
out=$(bash tests/annas-search-timeout/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  annas-search-timeout (no local KOReader)"; skipped="${skipped:+$skipped, }annas-search-timeout"
else echo "$out" | grep -E '^FAIL|attempt to|rror'; echo "FAIL"; fail=1; fi

section "State files (replaced whole or not at all)"
out=$(bash tests/state-files/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  state-files (no local KOReader)"; skipped="${skipped:+$skipped, }state-files"
else echo "$out" | grep -E '^FAIL|attempt to|rror'; echo "FAIL"; fail=1; fi

section "GitHub downloads (certificate chain and site name are checked)"
out=$(bash tests/tls-check/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"; echo "$out" | grep '^SKIP' || true
elif [ $rc -eq 3 ]; then echo "SKIPPED  tls-check (no local KOReader or no openssl)"; skipped="${skipped:+$skipped, }tls-check"
else echo "$out" | grep -E '^FAIL|attempt to|rror'; echo "FAIL"; fail=1; fi

section "Cover pages (a page turn doesn't wait for its covers)"
out=$(bash tests/cover-pages/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  cover-pages (no local KOReader)"; skipped="${skipped:+$skipped, }cover-pages"
else echo "$out" | grep -E '^FAIL|attempt to|rror'; echo "FAIL"; fail=1; fi

section "Cover pages, live (desktop KOReader, a slow server, pages turned and the menu closed mid-fetch)"
out=$(bash tests/cover-pages/live.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  cover-pages live (no local KOReader)"; skipped="${skipped:+$skipped, }cover-pages-live"
else echo "$out" | grep -E '^FAIL|attempt to|rror'; echo "FAIL"; fail=1; fi

section "Catalog paging (the library is read whole at any Calibre-Web page size)"
out=$(bash tests/catalog-paging/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  catalog-paging (no local KOReader)"; skipped="${skipped:+$skipped, }catalog-paging"
else echo "$out" | grep -E '^FAIL|attempt to|rror'; echo "FAIL"; fail=1; fi

section "Addresses (typed without http://, or with a stray space)"
out=$(bash tests/addresses/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks"
elif [ $rc -eq 3 ]; then echo "SKIPPED  addresses (no local KOReader)"; skipped="${skipped:+$skipped, }addresses"
else echo "$out" | grep -E '^FAIL|attempt to|rror'; echo "FAIL"; fail=1; fi

section "Rename migration (a Bookbridge build inside the old shelfmark.koplugin folder moves itself)"
out=$(bash tests/rename-migration/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks -- copies itself, disables the old folder, offers a restart, then removes the old folder"
elif [ $rc -eq 3 ]; then echo "SKIPPED  rename-migration (no local KOReader)"; skipped="${skipped:+$skipped, }rename-migration"
else echo "$out" | grep -E '^FAIL'; echo "FAIL"; fail=1; fi

section "Automatic updates (stale install, a wake, the served build installs itself)"
out=$(bash tests/auto-update/unit.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') unit checks -- a failed check retries in 10 min, a completed one starts the 6 h clock"
elif [ $rc -ne 3 ]; then echo "$out" | grep -E '^FAIL|attempt|error'; echo "FAIL"; fail=1; fi
out=$(bash tests/auto-update/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks -- checks unprompted, installs silently, asks only about the restart, throttled"
elif [ $rc -eq 3 ]; then echo "SKIPPED  auto-update (no local KOReader)"; skipped="${skipped:+$skipped, }auto-update"
else echo "$out" | grep -E '^FAIL'; echo "FAIL"; fail=1; fi

section "Hardcover + Bookshelf hot parking (real Bookshelf plugin, desktop KOReader)"
out=$(bash tests/hardcover-park/run.sh 2>&1); rc=$?
if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') checks -- the park is treated as the close"
elif [ $rc -eq 3 ]; then echo "SKIPPED  hardcover-park ($(echo "$out" | grep '^SKIP' | cut -c7-))"; skipped="${skipped:+$skipped, }hardcover-park"
else echo "$out" | grep -E '^FAIL'; echo "FAIL"; fail=1; fi

# Prefers a local KOReader Linux install (identical frontend and luajit, no
# device needed) -- with or without --no-device, since it touches no device --
# then the Kindle over ssh (never with --no-device), then SKIPPED.
section "update-check suite (needs KOReader's luajit: local install or the Kindle)"
KLOCAL=${KOREADER_DIR:-$(ls -d ~/.local/opt/koreader-*/lib/koreader 2>/dev/null | sort -V | tail -1)}
if [ -x "${KLOCAL:-/nonexistent}/luajit" ]; then
  out=$(KOREADER_DIR="$KLOCAL" bash tests/update-check/run.sh local 2>&1)
  if echo "$out" | grep -q "=== 0 failure(s)"; then echo "PASS  on local KOReader ($KLOCAL)"
  else echo "$out" | grep -E "^FAIL|failure\(s\)|No update source|No local KOReader"; echo "FAIL"; fail=1; fi
elif [ $NODEV -eq 1 ]; then
  echo "SKIPPED  --no-device and no local KOReader"; skipped="update-check (by request)"
elif ! timeout 8 ssh -o ConnectTimeout=5 -o BatchMode=yes "$DEV" true >/dev/null 2>&1; then
  echo "SKIPPED  no local KOReader and $DEV unreachable over ssh -- wake it, or pass --no-device"; skipped="update-check (device unreachable)"
else
  out=$(bash tests/update-check/run.sh "$DEV" 2>&1)
  if echo "$out" | grep -q "=== 0 failure(s)"; then echo "PASS  on $DEV"
  else echo "$out" | grep -E "^FAIL|failure\(s\)|No update source"; echo "FAIL"; fail=1; fi
fi

section "sync dry-run against the live library"
out=$(bash tests/sync-dry-run/run.sh 2>&1)
if echo "$out" | grep -q "ALL SCENARIOS CLEAN"; then echo "PASS  all scenarios clean"
else echo "$out" | grep -E "^FAIL|LUA ERROR|did not converge|FAILURES" | head -20; echo "FAIL"; fail=1; fi

# Request counts vs baseline. A rise is a WARNING, never a failure: the
# scenarios come from the live library, which grows. It still has to be
# looked at -- see the note at the top of baseline.txt.
counts=$(echo "$out" | grep -oE "tag=[a-z_]+ requests=[0-9]+" | sed 's/tag=//;s/ requests=/ /')
if [ -n "$counts" ]; then
  while read -r tag n; do
    b=$(awk -v t="$tag" '$1==t{print $2}' "$BASE")
    if   [ -z "$b" ];        then printf '  %-26s %4s  (no baseline)\n' "$tag" "$n"
    elif [ "$n" -gt "$b" ];  then printf '  %-26s %4s  WARN up from %s\n' "$tag" "$n" "$b"
    elif [ "$n" -lt "$b" ];  then printf '  %-26s %4s  down from %s\n' "$tag" "$n" "$b"
    else                          printf '  %-26s %4s  = baseline\n' "$tag" "$n"; fi
  done <<< "$counts"
  if [ $UPDATE -eq 1 ]; then
    build=$(python3 -c "import json;print(json.load(open('bookbridge.koplugin/manifest.json'))['build'])")
    { grep '^#' "$BASE" | grep -v '^# Recorded '
      echo "# Recorded $(date +%F) at build $build."
      echo "$counts"; } > "$BASE.tmp" && mv "$BASE.tmp" "$BASE"
    echo "  baseline.txt rewritten"
  fi
fi

# Live sync: the real plugin inside a real KOReader (Linux build) against a
# throwaway CWA -- the only suite that reaches the upload and post-upload
# registration path. Slow (~1 min), needs docker + a local KOReader + the
# stack's compose file, and it restarts the local KOReader. exit 3 = its
# prerequisites are missing, which is SKIPPED here, not FAIL.
section "live sync (real KOReader + sandbox CWA; reaches the upload path)"
if [ $NODEV -eq 1 ]; then
  echo "SKIPPED  --no-device"; skipped="${skipped:+$skipped, }live-sync (by request)"
else
  out=$(bash tests/live-sync/run.sh 2>&1); rc=$?
  if [ $rc -eq 0 ]; then echo "PASS  $(echo "$out" | grep -c '^PASS') assertions"
  elif [ $rc -eq 3 ]; then echo "$out" | grep '^SKIP' | sed 's/^SKIP /SKIPPED  /'; skipped="${skipped:+$skipped, }live-sync (prerequisites missing)"
  else echo "$out" | grep -E '^FAIL|^=== LIVE'; echo "FAIL"; fail=1; fi

  # Duplicate-upload guard: a book whose embedded author disagrees with its
  # filename, synced twice, must leave ONE copy in CWA (the on-device bug).
  out=$(bash tests/live-sync/dup-guard.sh 2>&1); rc=$?
  if [ $rc -eq 0 ]; then echo "PASS  dup-guard: $(echo "$out" | grep -c '^PASS') assertions, no duplicate"
  elif [ $rc -eq 3 ]; then echo "SKIPPED  dup-guard (prerequisites missing)"; skipped="${skipped:+$skipped, }dup-guard"
  else echo "$out" | grep -E '^FAIL|^=== DUP'; echo "FAIL"; fail=1; fi
fi

printf '\n'
if [ $fail -ne 0 ]; then
  echo "CHECKS FAILED"; exit 1
elif [ -n "$skipped" ] && [ $NODEV -eq 0 ]; then
  echo "NOT GREEN: skipped $skipped -- every local check passed, but a partial pass is not a pass"; exit 1
elif [ -n "$skipped" ]; then
  echo "LOCAL CHECKS GREEN (skipped $skipped)"; exit 0
else
  echo "ALL CHECKS GREEN"; exit 0
fi
