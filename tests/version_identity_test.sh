#!/bin/sh
set -eu

# Report a version identity test failure and stop.
fail() {
    printf '%s\n' "version identity test: $1" >&2
    exit 1
}

# Modify one version input and require a dirty version suffix.
assert_dirty() {
    path=$1
    if [ "$path" = tests/version-input.tmp ]; then
        : >"$tmp/git/$path"
    else
        printf '\n' >>"$tmp/git/$path"
    fi
    TZ=UTC zig build --build-file "$tmp/git/build.zig" version
    value=$(cat "$tmp/git/zig-out/version")
    case "$value" in
        *.dirty) ;;
        *) fail "$path did not mark the version dirty" ;;
    esac
    if [ "$path" = tests/version-input.tmp ]; then
        rm "$tmp/git/$path"
    else
        git -C "$tmp/git" show "HEAD:$path" >"$tmp/git/$path"
    fi
}

tmp=$(mktemp -d "${TMPDIR:-/tmp}/bbr-version.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
export ZIG_LOCAL_CACHE_DIR="$tmp/zig-cache"

git ls-files -co --exclude-standard | while IFS= read -r path; do
    if [ -e "$path" ] || [ -L "$path" ]; then
        printf '%s\n' "$path"
    fi
done >"$tmp/files"
tar -cf "$tmp/source.tar" -T "$tmp/files"
mkdir "$tmp/git" "$tmp/source-copy"
tar -xf "$tmp/source.tar" -C "$tmp/git"
tar -xf "$tmp/source.tar" -C "$tmp/source-copy"

git -C "$tmp/git" init -q
git -C "$tmp/git" add --all
GIT_AUTHOR_DATE='@1711283696 +0000' GIT_COMMITTER_DATE='@1711283696 +0000' \
    git -C "$tmp/git" -c user.name=bbr -c user.email=bbr@example.invalid commit -q -m fixture

commit=$(git -C "$tmp/git" rev-parse HEAD)
epoch=$(git -C "$tmp/git" log -1 --format=%ct HEAD)

TZ=UTC zig build --build-file "$tmp/git/build.zig" version
utc=$(cat "$tmp/git/zig-out/version")
sleep 1
TZ=Pacific/Honolulu zig build --build-file "$tmp/git/build.zig" version
honolulu=$(cat "$tmp/git/zig-out/version")
[ "$utc" = "$honolulu" ] || fail "wall clock or time zone changed the version"

printf '\n' >>"$tmp/git/README.md"
: >"$tmp/git/src/.DS_Store"
TZ=Europe/Berlin zig build --build-file "$tmp/git/build.zig" version
excluded=$(cat "$tmp/git/zig-out/version")
[ "$utc" = "$excluded" ] || fail "documentation or ignored files marked the version dirty"

SOURCE_DATE_EPOCH=$epoch BBR_VERSION_COMMIT=$commit BBR_VERSION_SEQUENCE=0 BBR_VERSION_DIRTY=0 \
    TZ=Asia/Tokyo zig build --build-file "$tmp/source-copy/build.zig" version
explicit=$(cat "$tmp/source-copy/zig-out/version")
[ "$utc" = "$explicit" ] || fail "Git '$utc' and explicit '$explicit' source-copy versions differ"

assert_dirty build.zig
assert_dirty build.zig.zon
assert_dirty build/version.zig
assert_dirty src/main.zig
assert_dirty tests/version-input.tmp
assert_dirty vendors/sqlite/sqlite3.c
assert_dirty .github/workflows/ci.yml
assert_dirty tools/pack_grammar_libraries.zig
assert_dirty tools/xz_pack.zig

git -C "$tmp/git" -c user.name=bbr -c user.email=bbr@example.invalid tag -a v2024.3.24-1 -m release
TZ=UTC zig build --build-file "$tmp/git/build.zig" version
release=$(cat "$tmp/git/zig-out/version")
short=$(printf '%.12s' "$commit")
[ "$release" = "bbr 2024.3.24-1+g$short" ] || fail "annotated release tag produced '$release'"
printf '\n' >>"$tmp/git/src/main.zig"
TZ=UTC zig build --build-file "$tmp/git/build.zig" version
dirty_release=$(cat "$tmp/git/zig-out/version")
[ "$dirty_release" = "bbr 2024.3.24-1+g$short.dirty" ] || fail "dirty release tag produced '$dirty_release'"
