#!/bin/bash
# The library catalog is read whole, whatever page size Calibre-Web uses.
#
# fetchCwaCatalog stepped through /opds/new 60 books at a time -- Calibre-
# Web's default "books per page". A library set to 25 a page then had 35 of
# every 60 books skipped, silently; the sync treated those as not in the
# library. The step is now the number of books the page actually held.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); REPO=$(cd "$HERE/../.." && pwd); M="$REPO/bookbridge.koplugin/main.lua"
KDIR=${KOREADER_DIR:-$(ls -d ~/.local/opt/koreader-*/lib/koreader 2>/dev/null | sort -V | tail -1)}
[ -x "${KDIR:-/nonexistent}/luajit" ] || { echo "SKIP  no local KOReader (set KOREADER_DIR)"; exit 3; }
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
{ grep -E '^local CATALOG_(PAGE|MAX_PAGES) = ' "$M"
  awk '/^local function fetchCwaCatalog\(/{f=1} f{print} f&&/^end$/{exit}' "$M"
  echo 'return fetchCwaCatalog'; } > "$W/fn.lua"
grep -q "local function fetchCwaCatalog" "$W/fn.lua" || { echo "FAIL  could not extract fetchCwaCatalog"; exit 1; }
W="$W" "$KDIR/luajit" - <<'LUA'
local W = os.getenv("W")
decodeHtmlEntities = function(s) return s end
normalizeTitleWords = function(s) return { s } end
sortedWordList = function(t) return t end
local TOTAL, PER, REQUESTS
doCwaRequest = function(_u, _n, _p, path)
    REQUESTS = REQUESTS + 1
    local offset = tonumber(path:match("offset=(%d+)"))
    local out = { "<feed>" }
    for n = offset + 1, math.min(offset + PER, TOTAL) do
        out[#out + 1] = string.format("<entry><title>Book %d</title><id>urn:uuid:u%d</id><updated>2026</updated><author><name>A %d</name></author></entry>", n, n, n)
    end
    out[#out + 1] = "</feed>"
    return table.concat(out), 200
end
local fetch = dofile(W .. "/fn.lua")
local pass, fail = 0, 0
local function ck(c, m) if c then pass = pass + 1; print("PASS  " .. m) else fail = fail + 1; print("FAIL  " .. m) end end
local function count(total, per)
    TOTAL, PER, REQUESTS = total, per, 0
    local cat = fetch("u", "n", "p")
    local n = 0
    for k in pairs(cat or {}) do if k ~= "__authors" then n = n + 1 end end
    return n, REQUESTS
end
local n, r = count(70, 60)
ck(n == 70 and r == 3, "60 a page (Calibre-Web's default): all 70 books, 3 requests (" .. n .. ", " .. r .. ")")
n, r = count(70, 25)
ck(n == 70, "25 a page: all 70 books, none skipped (" .. n .. ")")
n, r = count(70, 100)
ck(n == 70 and r == 2, "100 a page: all 70, and no page asked for twice (" .. n .. ", " .. r .. " requests)")
n, r = count(2500, 10)
ck(n == 2500, "a big library at 10 a page is still read whole (" .. n .. ")")
n, r = count(0, 60)
ck(n == 0 and r == 1, "an empty library: one request, no loop")
print(pass .. " passed, " .. fail .. " failed")
os.exit(fail == 0 and 0 or 1)
LUA
