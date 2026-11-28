#!/usr/bin/env bash
# Point a formula at the newest stable GitHub release of its project.
#
#   bin/bump-formula.sh <Formula/x.rb> [<version>]
#
# Works for any formula in this tap whose `url` lines are GitHub release assets
# (https://github.com/<owner>/<repo>/releases/download/<tag>/<asset>), each one
# directly followed by its `sha256` line: one pair (codingbooth, folio) or one
# per platform (viewmd). Homebrew reads the version from the tag in the URL, so
# such a formula has no `version` line.
#
# A formula WITH a `version` line (between its one url and the sha256) installs
# a file that carries its own version, apart from the release tag: codingbooth
# installs the `booth` wrapper, whose `VERSION=X.Y.Z` line moves only when the
# wrapper does, while every CodingBooth release ships it again. There the release
# is only where the file is fetched from:
#   - the newest release has the same file (same sha256): nothing changes, the
#     url stays on the release it has;
#   - the file's VERSION is new: url, version and sha256 move, `revision` goes;
#   - the file changed but its VERSION did not: url and sha256 move and
#     `revision` goes up by one (added after `license`), so brew still upgrades.
# The printed version is then the file's own, e.g. 0.17.0 or 0.17.0_1.
#
# With no <version>, it asks GitHub for the highest release that is not a draft
# or a pre-release and whose tag is X.Y.Z or vX.Y.Z (so CodingBooth's moving
# `latest` release and --rc tags never count), and bumps only when that is newer
# than the formula. With a <version> (X.Y.Z), it points the formula at that
# release whatever it is, keeping the tag's `v` style.
#
# Every asset of the new tag is downloaded and its sha256 taken from that
# download. Nothing is written unless all of them succeed.
#
# Last line of output: "changed <version>" or "unchanged <version>".
#
# BUMP_API_BASE and BUMP_DOWNLOAD_BASE override https://api.github.com and
# https://github.com (tests use file:// URLs); the formula always gets the
# github.com URL. GITHUB_TOKEN, when set, authenticates the API call.

set -euo pipefail

API_BASE="${BUMP_API_BASE:-https://api.github.com}"
DOWNLOAD_BASE="${BUMP_DOWNLOAD_BASE:-https://github.com}"

die() { echo "❌ $*" >&2; exit 1; }

if [[ $# -lt 1 || $# -gt 2 || "${1:-}" == -h || "${1:-}" == --help ]]; then
    echo "Usage: bin/bump-formula.sh <Formula/x.rb> [<version X.Y.Z>]" >&2
    exit 2
fi
FORMULA="$1"
WANT="${2:-}"
[[ -f "$FORMULA" ]] || die "No formula at $FORMULA"
if [[ -n "$WANT" && ! "$WANT" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "❌ Not a stable release version: '$WANT' (want X.Y.Z)" >&2
    exit 2
fi

URL_RE='^( *)url "https://github\.com/([^/]+)/([^/]+)/releases/download/([^/]+)/([^/"]+)"$'
SHA_RE='^( *)sha256 "([0-9a-f]{64})"$'
VERSION_RE='^( *)version "([0-9]+\.[0-9]+\.[0-9]+)"$'
REVISION_RE='^( *)revision ([0-9]+)$'
LICENSE_RE='^( *)license '

# ---- read the formula: one repo, one tag, every url followed by its sha256 ----
# (a `version` line may sit between the two; see the header)
REPO="" TAG="" ASSETS=() prev_url=0 n=0
OWN_VERSION="" OLD_SHA="" REVISION="" HAS_LICENSE=0
while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    if [[ $prev_url == 1 && "$line" =~ $VERSION_RE ]]; then
        OWN_VERSION="${BASH_REMATCH[2]}"
        continue
    fi
    if [[ $prev_url == 1 ]]; then
        [[ "$line" =~ $SHA_RE ]] || die "$FORMULA:$n: the line after a url is not its sha256"
        OLD_SHA="${BASH_REMATCH[2]}"
    fi
    prev_url=0
    [[ "$line" =~ $REVISION_RE ]] && REVISION="${BASH_REMATCH[2]}"
    [[ "$line" =~ $LICENSE_RE ]] && HAS_LICENSE=1
    if [[ "$line" =~ ^\ *url\ \" ]]; then
        [[ "$line" =~ $URL_RE ]] || die "$FORMULA:$n: not a GitHub release asset url: $line"
        repo="${BASH_REMATCH[2]}/${BASH_REMATCH[3]}" tag="${BASH_REMATCH[4]}"
        [[ -z "$REPO" || "$REPO" == "$repo" ]] || die "$FORMULA: urls point at two repos ($REPO, $repo)"
        [[ -z "$TAG"  || "$TAG"  == "$tag"  ]] || die "$FORMULA: urls point at two tags ($TAG, $tag)"
        REPO="$repo" TAG="$tag"
        ASSETS+=("${BASH_REMATCH[5]}")
        prev_url=1
    fi
done < "$FORMULA"
[[ $prev_url == 0 ]] || die "$FORMULA: the last url has no sha256 after it"
[[ ${#ASSETS[@]} -gt 0 ]] || die "$FORMULA: no GitHub release url found"
[[ "$TAG" =~ ^(v?)([0-9]+\.[0-9]+\.[0-9]+)$ ]] || die "$FORMULA: tag '$TAG' is not X.Y.Z or vX.Y.Z"
PREFIX="${BASH_REMATCH[1]}"
CURRENT="${BASH_REMATCH[2]}"
[[ -z "$OWN_VERSION" || ${#ASSETS[@]} -eq 1 ]] \
    || die "$FORMULA: a version line needs a formula with one url"
# What this formula calls its version: the file's own, or the release's.
SHOWN="${OWN_VERSION:-$CURRENT}"
[[ -n "$OWN_VERSION" && -n "$REVISION" && "$REVISION" != 0 ]] && SHOWN="${SHOWN}_${REVISION}"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fetch() {  # curl arguments
    curl -fsSL --retry 5 --retry-delay 3 --retry-all-errors "$@"
}

# ---- pick the target release ----
if [[ -n "$WANT" ]]; then
    NEW="$WANT"
    NEW_TAG="${PREFIX}${WANT}"
else
    auth=()
    [[ -n "${GITHUB_TOKEN:-}" ]] && auth=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
    fetch ${auth[@]+"${auth[@]}"} -H "Accept: application/vnd.github+json" \
        "${API_BASE}/repos/${REPO}/releases?per_page=100" -o "$TMP/releases.json" \
        || die "Could not list the releases of $REPO"
    # Sort on the number without the `v`, keep the tag as GitHub spells it.
    NEW_TAG=$(jq -r '.[] | select(.draft == false and .prerelease == false) | .tag_name' \
                  "$TMP/releases.json" \
              | grep -E '^v?[0-9]+\.[0-9]+\.[0-9]+$' \
              | awk '{ v = $0; sub(/^v/, "", v); print v " " $0 }' \
              | sort -V -k1,1 | tail -n 1 | cut -d' ' -f2 || true)
    [[ -n "$NEW_TAG" ]] || die "$REPO has no stable X.Y.Z release"
    NEW="${NEW_TAG#v}"
    if [[ "$NEW" == "$CURRENT" ]] \
       || [[ "$(printf '%s\n%s\n' "$CURRENT" "$NEW" | sort -V | tail -n 1)" == "$CURRENT" ]]; then
        echo "$(basename "$FORMULA" .rb): $CURRENT is the newest release of $REPO"
        echo "unchanged $SHOWN"
        exit 0
    fi
fi

# ---- download every asset of the new tag ----
# SHAS[i] belongs to the i-th url line (bash 3.2 on macOS has no assoc arrays).
SHAS=()
for asset in "${ASSETS[@]}"; do
    src="${DOWNLOAD_BASE}/${REPO}/releases/download/${NEW_TAG}/${asset}"
    fetch "$src" -o "$TMP/asset" || die "Could not download $src"
    sha=$(shasum -a 256 "$TMP/asset" | awk '{print $1}')
    SHAS+=("$sha")
    echo "${asset}  ${sha}"
done

# ---- a file with its own version: what moves depends on the file, not the tag ----
NEW_SHOWN="$NEW" NEW_OWN="" NEW_REVISION=""
if [[ -n "$OWN_VERSION" ]]; then
    NEW_OWN=$(grep -m 1 -E '^VERSION=[0-9]+\.[0-9]+\.[0-9]+$' "$TMP/asset" | cut -d= -f2 || true)
    [[ -n "$NEW_OWN" ]] || die "${ASSETS[0]} of $REPO $NEW_TAG has no VERSION=X.Y.Z line"
    if [[ "${SHAS[0]}" == "$OLD_SHA" ]]; then
        NEW_OWN="$OWN_VERSION" NEW_REVISION="$REVISION"
        if [[ -z "$WANT" ]]; then
            echo "$(basename "$FORMULA" .rb): ${ASSETS[0]} $SHOWN is the same file in $REPO $NEW_TAG"
            echo "unchanged $SHOWN"
            exit 0
        fi
    elif [[ "$NEW_OWN" == "$OWN_VERSION" ]]; then
        NEW_REVISION=$(( ${REVISION:-0} + 1 ))
        [[ $HAS_LICENSE == 1 || -n "$REVISION" ]] \
            || die "$FORMULA: no license line to put the revision after"
    elif [[ -z "$WANT" \
            && "$(printf '%s\n%s\n' "$OWN_VERSION" "$NEW_OWN" | sort -V | tail -n 1)" == "$OWN_VERSION" ]]; then
        die "${ASSETS[0]} of $REPO $NEW_TAG is $NEW_OWN, older than the formula's $OWN_VERSION"
    fi
    NEW_SHOWN="$NEW_OWN"
    [[ -n "$NEW_REVISION" && "$NEW_REVISION" != 0 ]] && NEW_SHOWN="${NEW_SHOWN}_${NEW_REVISION}"
fi

# ---- rewrite every url/sha256 pair into a copy, then replace the formula ----
i=-1 after_url=0
while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ $URL_RE ]]; then
        i=$((i + 1)) after_url=1
        printf '%surl "https://github.com/%s/releases/download/%s/%s"\n' \
            "${BASH_REMATCH[1]}" "$REPO" "$NEW_TAG" "${BASH_REMATCH[5]}"
    elif [[ $after_url == 1 && "$line" =~ $VERSION_RE ]]; then
        printf '%sversion "%s"\n' "${BASH_REMATCH[1]}" "$NEW_OWN"
    elif [[ $after_url == 1 && "$line" =~ $SHA_RE ]]; then
        printf '%ssha256 "%s"\n' "${BASH_REMATCH[1]}" "${SHAS[$i]}"
        after_url=0
    elif [[ -n "$OWN_VERSION" && "$line" =~ $REVISION_RE ]]; then
        # Kept only while the same VERSION has had more than one file.
        [[ -z "$NEW_REVISION" ]] || printf '%srevision %s\n' "${BASH_REMATCH[1]}" "$NEW_REVISION"
    elif [[ -n "$OWN_VERSION" && -n "$NEW_REVISION" && -z "$REVISION" && "$line" =~ $LICENSE_RE ]]; then
        printf '%s\n%srevision %s\n' "$line" "${BASH_REMATCH[1]}" "$NEW_REVISION"
    else
        printf '%s\n' "$line"
    fi
done < "$FORMULA" > "$TMP/new.rb"

if cmp -s "$FORMULA" "$TMP/new.rb"; then
    echo "unchanged $NEW_SHOWN"
else
    cat "$TMP/new.rb" > "$FORMULA"
    echo "$(basename "$FORMULA" .rb): $SHOWN → $NEW_SHOWN"
    echo "changed $NEW_SHOWN"
fi
