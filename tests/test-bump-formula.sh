#!/usr/bin/env bash
# Offline test for bin/bump-formula.sh. GitHub is faked with file:// URLs
# (BUMP_API_BASE, BUMP_DOWNLOAD_BASE). Run: tests/test-bump-formula.sh
#
# Locked in here:
#   - picks the highest stable X.Y.Z / vX.Y.Z release; drafts, pre-releases,
#     --rc tags and a moving `latest` release never count
#   - one url/sha256 pair and per-platform pairs both move; livecheck's
#     `url :stable` is untouched; the formula never gets the file:// URL
#   - nothing newer (or only older) prints "unchanged" and edits nothing
#   - an explicit version is used as given, keeping the tag's `v` style
#   - a formula with a `version` line follows the VERSION= inside its file, not
#     the tag: the same file in a newer release edits nothing; a new VERSION
#     moves url, version and sha256 and drops `revision`; a changed file with
#     the same VERSION moves url and sha256 and adds or raises `revision`
#   - a missing asset, a bad version, a url without its sha256, urls on two
#     tags, and (with a `version` line) a file without VERSION=, an older
#     VERSION or two urls all fail without editing the formula

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
BUMP="$HERE/../bin/bump-formula.sh"

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fail() { echo "❌ $*"; exit 1; }

export BUMP_API_BASE="file://$T/api"
export BUMP_DOWNLOAD_BASE="file://$T/dl"
unset GITHUB_TOKEN

release() {  # <owner/repo> <tag> <asset>...
    local repo="$1" tag="$2"; shift 2
    mkdir -p "$T/dl/$repo/releases/download/$tag"
    for a in "$@"; do echo "$repo $tag $a" > "$T/dl/$repo/releases/download/$tag/$a"; done
}
sha() { shasum -a 256 "$T/dl/$1/releases/download/$2/$3" | awk '{print $1}'; }
releases_json() {  # <owner/repo> <json>
    mkdir -p "$T/api/repos/$1"
    printf '%s\n' "$2" > "$T/api/repos/$1/releases"
}
OLD_SHA=$(printf '0%.0s' {1..64})

# ---- a single-asset formula, bare tags (like codingbooth) ----
release  o/one 1.2.0  tool
release  o/one 1.10.0 tool
release  o/one 1.11.0 tool
releases_json o/one '[
  {"tag_name":"latest",       "draft":false,"prerelease":false},
  {"tag_name":"1.11.0",       "draft":true, "prerelease":false},
  {"tag_name":"1.12.0--rc1",  "draft":false,"prerelease":false},
  {"tag_name":"2.0.0",        "draft":false,"prerelease":true},
  {"tag_name":"1.2.0",        "draft":false,"prerelease":false},
  {"tag_name":"1.10.0",       "draft":false,"prerelease":false}
]'
ONE="$T/one.rb"
write_one() {  # <tag>
    cat > "$ONE" <<RB
class One < Formula
  url "https://github.com/o/one/releases/download/$1/tool"
  sha256 "$OLD_SHA"

  livecheck do
    url :stable
  end
end
RB
}

write_one 1.2.0
out=$("$BUMP" "$ONE")
[[ "$(tail -n 1 <<<"$out")" == "changed 1.10.0" ]] || fail "one: wanted 1.10.0 (1.10 > 1.2, not draft 1.11, not latest/rc/pre): $out"
grep -qx '  url "https://github.com/o/one/releases/download/1.10.0/tool"' "$ONE" || fail "one: url: $(cat "$ONE")"
grep -qx "  sha256 \"$(sha o/one 1.10.0 tool)\"" "$ONE" || fail "one: sha256: $(cat "$ONE")"
grep -qx '    url :stable' "$ONE" || fail "one: livecheck url changed"
grep -q 'file://' "$ONE" && fail "one: download override leaked into the formula"

cp "$ONE" "$T/after.rb"
out=$("$BUMP" "$ONE")
[[ "$(tail -n 1 <<<"$out")" == "unchanged 1.10.0" ]] || fail "one: rerun: $out"
cmp -s "$ONE" "$T/after.rb" || fail "one: rerun edited the formula"

write_one 1.11.0; cp "$ONE" "$T/orig.rb"     # formula ahead of the newest release
out=$("$BUMP" "$ONE")
[[ "$(tail -n 1 <<<"$out")" == "unchanged 1.11.0" ]] || fail "one: downgraded: $out"
cmp -s "$ONE" "$T/orig.rb" || fail "one: edited when only older releases exist"

write_one 1.10.0
"$BUMP" "$ONE" 1.2.0 >/dev/null || fail "one: explicit version refused"
grep -qx '  url "https://github.com/o/one/releases/download/1.2.0/tool"' "$ONE" || fail "one: explicit version"

# ---- per-platform assets, v tags (like viewmd) ----
A=(app-darwin-arm64 app-darwin-amd64 app-linux-arm64 app-linux-amd64)
release o/multi v0.9.0 "${A[@]}"
release o/multi v0.10.0 "${A[@]}"
releases_json o/multi '[{"tag_name":"v0.9.0","draft":false,"prerelease":false},
                        {"tag_name":"v0.10.0","draft":false,"prerelease":false}]'
MULTI="$T/multi.rb"
{
    echo 'class Multi < Formula'
    for a in "${A[@]}"; do
        echo "    on_x do"
        echo "      url \"https://github.com/o/multi/releases/download/v0.9.0/$a\""
        echo "      sha256 \"$OLD_SHA\""
        echo "    end"
    done
    echo 'end'
} > "$MULTI"
out=$("$BUMP" "$MULTI")
[[ "$(tail -n 1 <<<"$out")" == "changed 0.10.0" ]] || fail "multi: $out"
for a in "${A[@]}"; do
    grep -A1 -x "      url \"https://github.com/o/multi/releases/download/v0.10.0/$a\"" "$MULTI" \
        | grep -qx "      sha256 \"$(sha o/multi v0.10.0 "$a")\"" || fail "multi: $a pair: $(cat "$MULTI")"
done
"$BUMP" "$MULTI" 0.9.0 >/dev/null || fail "multi: explicit version refused"
grep -q 'download/v0.9.0/app-linux-amd64"' "$MULTI" || fail "multi: explicit version lost the v"

# ---- refusals leave the formula alone ----
refuse() {  # <why> <formula> [<version>]
    local why="$1" f="$2"; shift 2
    cp "$f" "$T/orig.rb"
    "$BUMP" "$f" "$@" >/dev/null 2>&1 && fail "$why: accepted"
    cmp -s "$f" "$T/orig.rb" || fail "$why: formula edited"
}

# ---- a file with its own version (like codingbooth's booth wrapper) ----
wrapper() {  # <tag> <file content>: one release of o/own, listed as stable
    mkdir -p "$T/dl/o/own/releases/download/$1"
    printf '%s\n' "$2" > "$T/dl/o/own/releases/download/$1/wrap"
    OWN_TAGS+=("$1")
    local json="" t
    for t in "${OWN_TAGS[@]}"; do json+="{\"tag_name\":\"$t\",\"draft\":false,\"prerelease\":false},"; done
    releases_json o/own "[${json%,}]"
}
OWN_TAGS=()
OWN="$T/own.rb"
write_own() {  # <tag> <version> <sha256> [<revision>]
    {
        echo 'class Own < Formula'
        echo "  url \"https://github.com/o/own/releases/download/$1/wrap\""
        echo "  version \"$2\""
        echo "  sha256 \"$3\""
        echo '  license "MIT"'
        [[ -z "${4:-}" ]] || echo "  revision $4"
        echo '  version_scheme 1'
        echo 'end'
    } > "$OWN"
}
own_is() {  # <why> <tag> <version> <revision or ""> : url, version, sha256, revision
    grep -qx "  url \"https://github.com/o/own/releases/download/$2/wrap\"" "$OWN" || fail "$1: url: $(cat "$OWN")"
    grep -qx "  version \"$3\"" "$OWN" || fail "$1: version: $(cat "$OWN")"
    grep -qx "  sha256 \"$(sha o/own "$2" wrap)\"" "$OWN" || fail "$1: sha256: $(cat "$OWN")"
    if [[ -n "$4" ]]; then
        grep -A1 -x '  license "MIT"' "$OWN" | grep -qx "  revision $4" || fail "$1: revision $4 after license: $(cat "$OWN")"
    else
        grep -q revision "$OWN" && fail "$1: revision left behind: $(cat "$OWN")"
    fi
    return 0
}
wrapper 5.0.0 $'#!/bin/sh\nVERSION=0.3.0'
wrapper 5.1.0 $'#!/bin/sh\nVERSION=0.3.0'            # the same file again

write_own 5.0.0 0.3.0 "$(sha o/own 5.0.0 wrap)"; cp "$OWN" "$T/orig.rb"
out=$("$BUMP" "$OWN")
[[ "$(tail -n 1 <<<"$out")" == "unchanged 0.3.0" ]] || fail "own: same file in a newer release: $out"
cmp -s "$OWN" "$T/orig.rb" || fail "own: same file in a newer release edited the formula"

wrapper 5.2.0 $'#!/bin/sh\n# fixed\nVERSION=0.3.0'   # changed, VERSION not bumped
out=$("$BUMP" "$OWN")
[[ "$(tail -n 1 <<<"$out")" == "changed 0.3.0_1" ]] || fail "own: changed file, same VERSION: $out"
own_is "own: first revision" 5.2.0 0.3.0 1

wrapper 5.3.0 $'#!/bin/sh\n# fixed twice\nVERSION=0.3.0'
out=$("$BUMP" "$OWN")
[[ "$(tail -n 1 <<<"$out")" == "changed 0.3.0_2" ]] || fail "own: changed again: $out"
own_is "own: second revision" 5.3.0 0.3.0 2
out=$("$BUMP" "$OWN")
[[ "$(tail -n 1 <<<"$out")" == "unchanged 0.3.0_2" ]] || fail "own: rerun: $out"

wrapper 5.4.0 $'#!/bin/sh\nVERSION=0.4.0'
out=$("$BUMP" "$OWN")
[[ "$(tail -n 1 <<<"$out")" == "changed 0.4.0" ]] || fail "own: new VERSION: $out"
own_is "own: new VERSION drops the revision" 5.4.0 0.4.0 ""

"$BUMP" "$OWN" 5.0.0 >/dev/null || fail "own: explicit release refused"
own_is "own: explicit release takes that file's VERSION" 5.0.0 0.3.0 ""

wrapper 5.5.0 $'#!/bin/sh\nVERSION=0.2.0'
write_own 5.4.0 0.4.0 "$(sha o/own 5.4.0 wrap)"
refuse "file older than the formula" "$OWN"
wrapper 5.6.0 $'#!/bin/sh\necho no version here'
refuse "file without VERSION="       "$OWN"
printf '  url "https://github.com/o/own/releases/download/5.4.0/other"\n  sha256 "%s"\n' "$OLD_SHA" >> "$OWN"
refuse "version line with two urls"  "$OWN"
rm "$T/dl/o/multi/releases/download/v0.10.0/app-linux-arm64"
refuse "one asset missing"   "$MULTI"
write_one 1.2.0
refuse "--rc version"        "$ONE" 1.12.0--rc1
refuse "release not there"   "$ONE" 3.0.0
sed -i.bak '/sha256/d' "$ONE"; rm -f "$ONE.bak"
refuse "url without sha256"  "$ONE"
write_one 1.2.0
printf '  url "https://github.com/o/one/releases/download/1.10.0/tool"\n  sha256 "%s"\n' "$OLD_SHA" >> "$ONE"
refuse "urls on two tags"    "$ONE"

echo "✅ bump-formula picks the newest stable release, rewrites every url/sha256 pair, and follows a file's own VERSION"
