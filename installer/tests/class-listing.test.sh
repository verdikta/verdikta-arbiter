#!/bin/bash
# installer/util/class-listing.json: the classes this release serves, as data a tool reads before
# anything is installed. Run: bash installer/tests/class-listing.test.sh
#
# The whole listing is held to the pinned @verdikta/common where common is installed
# (code-runner/test/unit/classListing.test.js). That test runs only when code-runner/ changes, so
# this one holds what can be held with no dependency: the file is there, both installers copy it,
# it was generated from the common this release pins, and its reserved class is the installer's
# canary class. Where common is installed it also runs the generator's own check.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(cd "$ROOT/.." && pwd)"
pass=0; fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }
is() { if [ "$2" = "$3" ]; then ok; else bad "$1: got '$2', expected '$3'"; fi; }

LISTING="$ROOT/util/class-listing.json"

# 1. The files, and both installers copy them into the install directory.
for f in class-listing.js class-listing.json; do
    if [ -f "$ROOT/util/$f" ]; then ok; else bad "$f is not in installer/util"; fi
    if grep -q "$f" "$ROOT/bin/install.sh"; then ok; else bad "install.sh does not copy $f"; fi
    if grep -q "$f" "$ROOT/bin/upgrade-arbiter.sh"; then ok; else bad "upgrade-arbiter.sh does not copy $f"; fi
done
if [ -f "$ROOT/config/class-policy.json" ]; then ok; else bad "installer/config/class-policy.json is missing"; fi

# 2. What the file says of itself, read with node alone.
read_listing() {
    node -e '
      const l = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
      const get = { schema: () => l.schema, common: () => l.from.common, classes: () => l.classes.length,
        reserved: () => l.classes.filter((c) => c.reserved).map((c) => c.id).join(" "),
        defaults: () => l.defaultClassIds.join(" "),
        defaultsListed: () => l.defaultClassIds.every((id) => l.classes.some((c) => c.id === id && !c.reserved)),
        oneLine: () => l.classes.every((c) => [c.name, c.status, c.description, c.reserved && c.reserved.for]
          .every((t) => t == null || (typeof t === "string" && t.length <= 300 && !/[\n\r\t]/.test(t)))),
        ids: () => new Set(l.classes.map((c) => c.id)).size === l.classes.length };
      console.log(String(get[process.argv[2]]()));' "$LISTING" "$1" 2>/dev/null
}
is "the listing's schema" "$(read_listing schema)" "verdikta.class-listing/1"
if [ "$(read_listing classes)" -ge 1 ] 2>/dev/null; then ok; else bad "the listing holds no class"; fi
is "every default class is listed and not reserved" "$(read_listing defaultsListed)" "true"
is "every text field is one bounded line" "$(read_listing oneLine)" "true"
is "no class id twice" "$(read_listing ids)" "true"

# 3. It was generated from the common this release pins: a bump without `class-listing.js write`
#    leaves a listing of another release's classes.
for component in code-runner ai-node external-adapter; do
    pin=$(node -e 'const p = require(process.argv[1]); console.log((p.dependencies || {})["@verdikta/common"] || "");' "$REPO/$component/package.json" 2>/dev/null)
    is "the listing's common is $component's pin (run: node installer/util/class-listing.js write)" "$(read_listing common)" "$pin"
done

# 4. The one reserved class is the class the registration gate treats as the canary class.
canary=$(sed -n 's/^const CANARY_CLASS = \([0-9][0-9]*\);.*/\1/p' "$ROOT/util/code-review-check.js" | head -n1)
if [ -n "$canary" ]; then ok; else bad "code-review-check.js names no CANARY_CLASS"; fi
is "the reserved class is the gate's canary class" "$(read_listing reserved)" "$canary"

# 5. Where common is installed, the generator's own check: the shipped file is what it gives.
if [ -d "$REPO/code-runner/node_modules/@verdikta/common" ]; then
    if node "$ROOT/util/class-listing.js" check; then ok; else bad "class-listing.js check"; fi
    # And the check does fail on a file that is not the generator's.
    T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
    sed 's/"defaultClassIds": \[/"defaultClassIds": [1,/' "$LISTING" > "$T/other.json"
    if node "$ROOT/util/class-listing.js" check --file "$T/other.json" 2>/dev/null; then bad "check passed a changed listing"; else ok; fi
else
    echo "note: @verdikta/common is not installed under code-runner/, so class-listing.js check was not run here"
fi

echo "class-listing: $pass passed, $fail failed"
[ "$fail" = "0" ]
