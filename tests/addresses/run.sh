#!/bin/bash
# A server address typed without "http://", or with a stray space or slash,
# is stored in a form the request layer can use (Bookbridge.tidyAddress).
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); REPO=$(cd "$HERE/../.." && pwd); M="$REPO/bookbridge.koplugin/main.lua"
KDIR=${KOREADER_DIR:-$(ls -d ~/.local/opt/koreader-*/lib/koreader 2>/dev/null | sort -V | tail -1)}
[ -x "${KDIR:-/nonexistent}/luajit" ] || { echo "SKIP  no local KOReader (set KOREADER_DIR)"; exit 3; }
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
awk '/^function Bookbridge.tidyAddress\(/{f=1} f{print} f&&/^end$/{exit}' "$M" > "$W/fn.lua"
grep -q "tidyAddress" "$W/fn.lua" || { echo "FAIL  could not extract tidyAddress"; exit 1; }
n=$(grep -c 'Bookbridge.tidyAddress(fields' "$M")
[ "$n" = 5 ] && echo "PASS  all five address boxes go through it" || { echo "FAIL  $n address boxes use tidyAddress (wanted 5)"; exit 1; }
W="$W" "$KDIR/luajit" - <<'LUA'
Bookbridge = {}; dofile(os.getenv("W") .. "/fn.lua")
local fail = 0
for _, c in ipairs{
    { "192.168.1.5:8084", "http://192.168.1.5:8084", "no scheme: http:// added" },
    { "books.example.org", "http://books.example.org", "a bare name too" },
    { " http://a.b:1/ ", "http://a.b:1", "spaces and a trailing slash dropped" },
    { "https://x.y//", "https://x.y", "https kept as typed" },
    { "", nil, "an empty box stays unset" },
    { "   ", nil, "so does one holding only spaces" },
} do
    local got = Bookbridge.tidyAddress(c[1])
    if got == c[2] then print("PASS  " .. c[3]) else fail = fail + 1; print("FAIL  " .. c[3] .. ": " .. tostring(got)) end
end
os.exit(fail == 0 and 0 or 1)
LUA
