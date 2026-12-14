#!/bin/sh
set -eu

# Report a release validation failure and stop.
fail() {
    printf '%s\n' "release validation: $1" >&2
    exit 1
}

[ "$#" = 1 ] || fail "expected one triggering tag"
tag=$1
case "$tag" in
    v*) ;;
    *) fail "triggering tag must start with v" ;;
esac
printf '%s\n' "$tag" | grep -Eq '^v[0-9]{4}\.([1-9]|1[0-2])\.([1-9]|[12][0-9]|3[01])-[1-9][0-9]*$' \
    || fail "triggering tag must match vYYYY.M.D-N"

[ -z "$(git status --porcelain=v1 --untracked-files=all --ignored=no)" ] \
    || fail "checkout is dirty"

head=$(git rev-parse HEAD)
exact_count=0
exact_type=
while read -r exact_tag object_type; do
    case "$exact_tag" in
        v*)
            exact_count=$((exact_count + 1))
            [ "$exact_tag" = "$tag" ] || fail "conflicting release tag points at HEAD"
            exact_type=$object_type
            ;;
    esac
done <<EOF
$(git for-each-ref --points-at="$head" --format='%(refname:short) %(objecttype)' refs/tags)
EOF
[ "$exact_count" = 1 ] || fail "triggering tag must be the only release tag at HEAD"
[ "$exact_type" = tag ] || fail "triggering tag must be annotated"

tag_object=
tag_type=
while read -r field value rest; do
    case "$field" in
        object) tag_object=$value ;;
        type) tag_type=$value ;;
        '') break ;;
    esac
done <<EOF
$(git cat-file tag "$tag")
EOF
[ "$tag_type" = commit ] && [ "$tag_object" = "$head" ] \
    || fail "triggering tag must point directly at HEAD"

release=${tag#v}
release_date=${release%-*}
sequence=${release##*-}
epoch=$(git show -s --format=%ct HEAD)
if utc_date=$(date -u -d "@$epoch" '+%Y %m %d' 2>/dev/null); then
    :
else
    utc_date=$(date -u -r "$epoch" '+%Y %m %d')
fi
read -r year month day <<EOF
$utc_date
EOF
commit_date="$year.${month#0}.${day#0}"
[ "$release_date" = "$commit_date" ] || fail "tag date does not match the UTC committer date"

release_count=1
release_max=$sequence
for other_tag in $(git tag --list "v$release_date-*"); do
    [ "$other_tag" = "$tag" ] && continue
    printf '%s\n' "$other_tag" | grep -Eq '^v[0-9]{4}\.([1-9]|1[0-2])\.([1-9]|[12][0-9]|3[01])-[1-9][0-9]*$' \
        || fail "malformed release tag exists for $release_date"
    other_sequence=${other_tag##*-}
    release_count=$((release_count + 1))
    if [ "$other_sequence" -gt "$release_max" ]; then
        release_max=$other_sequence
    fi
done
[ "$release_count" = "$release_max" ] || fail "release sequence history has a reuse or skip"

package_version=
package_count=0
while IFS= read -r line; do
    case "$line" in
        *'.version = "'*)
            value=${line#*\"}
            package_version=${value%%\"*}
            package_count=$((package_count + 1))
            ;;
    esac
done <build.zig.zon
[ "$package_count" = 1 ] && [ "$package_version" = "$release" ] \
    || fail "package version must equal $release"

short_commit=$(printf '%.12s' "$head")
expected="bbr $release+g$short_commit"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/bbr-release-source.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
zig build
git_version=$(XDG_CACHE_HOME="$tmp/cache" ./zig-out/bin/bbr --version)
[ "$git_version" = "$expected" ] || fail "Git build version '$git_version' does not equal '$expected'"

mkdir "$tmp/source"
git archive --format=tar HEAD | tar -xf - -C "$tmp/source"
[ ! -e "$tmp/source/.git" ] || fail "source copy contains Git metadata"
(
    cd "$tmp/source"
    SOURCE_DATE_EPOCH=$epoch \
    BBR_VERSION_COMMIT=$head \
    BBR_VERSION_SEQUENCE=$sequence \
    BBR_VERSION_DIRTY=0 \
        zig build
)
explicit_version=$(XDG_CACHE_HOME="$tmp/cache" "$tmp/source/zig-out/bin/bbr" --version)
[ "$explicit_version" = "$expected" ] \
    || fail "source-copy version '$explicit_version' does not equal '$expected'"
