#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
bash -n "$DIR/update-mods.sh"

# shellcheck source=./update-mods.sh
source "$DIR/update-mods.sh"

assert_eq() {
  if [[ "$1" != "$2" ]]; then
    printf 'FAIL: %s\n  got:  %q\n  want: %q\n' "$3" "$1" "$2" >&2
    exit 1
  fi
}

# 1. safe_filename strips traversal, query strings, and ensures .jar
assert_eq "$(safe_filename '../../evil.jar')" "evil.jar" "path traversal"
assert_eq "$(safe_filename 'https://example.com/mods/cool-mod-1.0.jar?dl=1#frag')" "cool-mod-1.0.jar" "url query/fragment"
assert_eq "$(safe_filename 'https://example.com/download/latest')" "latest.jar" "missing .jar suffix"
assert_eq "$(safe_filename '///')" "custom-mod.jar" "empty basename fallback"

# 2. parse_mods_list splits slugs, URLs, comments, CRLF, and invalid lines
TMP_TEST="$(mktemp -d)"
trap 'rm -rf "$TMP_TEST"' EXIT

printf '# comment\r\n  sodium \r\n\nhttps://example.com/custom.jar\r\nbad slug!\nfabric-api\n' >"$TMP_TEST/mods.txt"
slugs=() urls=() invalid=()
parse_mods_list "$TMP_TEST/mods.txt" slugs urls invalid
assert_eq "${slugs[*]}" "sodium fabric-api" "parsed slugs"
assert_eq "${urls[*]}" "https://example.com/custom.jar" "parsed custom urls"
assert_eq "${invalid[*]}" "bad slug!" "parsed invalid entries"

# 3. backup_and_install backs up existing jars into MC_DIR before installing new ones
MC_DIR="$TMP_TEST"
MODS_DIR="$TMP_TEST/custom-mods"
STAGE_DIR="$TMP_TEST/stage"
mkdir -p "$MODS_DIR" "$STAGE_DIR"
touch "$MODS_DIR/old-mod.jar" "$STAGE_DIR/new-mod.jar"
backup_and_install "$STAGE_DIR" >/dev/null
[[ -f "$MODS_DIR/new-mod.jar" ]] || { echo "FAIL: new-mod.jar not installed" >&2; exit 1; }
[[ ! -f "$MODS_DIR/old-mod.jar" ]] || { echo "FAIL: old-mod.jar not moved out" >&2; exit 1; }
backup_count="$(find "$TMP_TEST" -maxdepth 2 -path "$TMP_TEST/mods-backup-*/old-mod.jar" | wc -l)"
assert_eq "$backup_count" "1" "old mod backed up"

# 3b. backup_and_install with do_backup=0 deletes old jars without creating a new backup
touch "$STAGE_DIR/newer-mod.jar"
backup_and_install "$STAGE_DIR" 0 >/dev/null
[[ -f "$MODS_DIR/newer-mod.jar" ]] || { echo "FAIL: newer-mod.jar not installed" >&2; exit 1; }
[[ ! -f "$MODS_DIR/new-mod.jar" ]] || { echo "FAIL: previous jar not removed" >&2; exit 1; }
backup_dirs="$(find "$TMP_TEST" -maxdepth 1 -type d -name 'mods-backup-*' | wc -l)"
assert_eq "$backup_dirs" "1" "no extra backup dir created when do_backup=0"

# 4. parent_mc_version strips only a third (patch) segment
assert_eq "$(parent_mc_version '26.4.1')" "26.4" "patch version parent"
assert_eq "$(parent_mc_version '1.21.4')" "1.21" "legacy patch version parent"
assert_eq "$(parent_mc_version '26.4')" "" "two-part version has no parent"

echo "PASS: all checks passed."
