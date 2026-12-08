#!/bin/bash
# State files (Hardcover map, sync registry, pending lists) are replaced whole
# or not at all. Written with io.open(path, "w") they were emptied before the
# encode ran: an encode error, a full disk or a power cut left "" on disk, the
# loaders read that as {}, and the next save made the loss permanent -- for
# the sync registry that means every tracked book uploads again.
#
# Offline. Needs KOReader's luajit only.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); REPO=$(cd "$HERE/../.." && pwd)
KDIR=${KOREADER_DIR:-$(ls -d ~/.local/opt/koreader-*/lib/koreader 2>/dev/null | sort -V | tail -1)}
[ -x "${KDIR:-/nonexistent}/luajit" ] || { echo "SKIP  no local KOReader (set KOREADER_DIR)"; exit 3; }
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
M="$REPO/bookbridge.koplugin/main.lua"
{ awk '/^local function writeJsonAtomic\(/{f=1} f{print} f&&/^end$/{exit}' "$M"; echo "WRITE = writeJsonAtomic"; } > "$W/fns.lua"
grep -q "os.rename" "$W/fns.lua" || { echo "FAIL  extraction failed"; exit 1; }
cd "$KDIR" || exit 1
KDIR="$KDIR" SRC="$W/fns.lua" W="$W" ./luajit - <<'LUA'
local KDIR, SRC, W = os.getenv("KDIR"), os.getenv("SRC"), os.getenv("W")
package.path = KDIR.."/?.lua;"..KDIR.."/frontend/?.lua;"..KDIR.."/common/?.lua;"..package.path
package.cpath = KDIR.."/common/?.so;"..KDIR.."/libs/?.so;"..package.cpath
JSON = require("json")
assert(load(io.open(SRC):read("*a")))()
local pass, fail = 0, 0
local function ck(c,m) if c then pass=pass+1; print("PASS  "..m) else fail=fail+1; print("FAIL  "..m) end end
local function slurp(p) local f = io.open(p); if not f then return nil end local s = f:read("*a"); f:close(); return s end
local path = W.."/state.json"
ck(WRITE(path, { a = { title = "Dune", decision = "sync" } }) == true, "a table is written")
ck(JSON.decode(slurp(path)).a.title == "Dune" and slurp(path..".tmp") == nil, "...readable, and no .tmp left behind")
local before = slurp(path)
ck(WRITE(path, { bad = function() end }) == false, "a table that can't be encoded reports failure")
ck(slurp(path) == before, "...and the file already on disk is untouched (it used to be emptied)")
ck(slurp(path..".tmp") == nil, "...with no .tmp left behind")
ck(WRITE(W.."/no/such/dir/state.json", {}) == false, "an unwritable folder reports failure")
ck(WRITE(path, {}) == true and slurp(path) ~= before, "a later good write replaces it")
print("=== "..pass.." passed, "..fail.." failure(s)")
os.exit(fail==0 and 0 or 1)
LUA
