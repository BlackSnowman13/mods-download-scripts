#!/usr/bin/env bash
set -euo pipefail

API="https://api.modrinth.com/v2"
UA="fabric-mod-updater/1.0 (curl-bash)"
MC_DIR="$HOME/.minecraft"
MODS_DIR="$MC_DIR/mods"
TMP_DIR=""

cleanup() { [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]] && rm -rf "$TMP_DIR"; }
trap cleanup EXIT

ask() {
  local reply
  printf '%s' "$1" >/dev/tty
  IFS= read -r reply </dev/tty || exit 0
  printf '%s' "$reply"
}

api_get() { curl -fsSL -H "User-Agent: $UA" "$1"; }
api_post() { curl -fsSL -H "User-Agent: $UA" -H "Content-Type: application/json" -d "$2" "$1"; }

check_deps() {
  for cmd in curl sha1sum jq; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      echo "Missing required tool: $cmd" >&2
      [[ "$cmd" == "jq" ]] && echo "Install jq: sudo apt install jq  # or: sudo pacman -S jq / sudo dnf install jq" >&2
      exit 1
    fi
  done
  if [[ ! -r /dev/tty ]]; then
    echo "Interactive terminal (/dev/tty) required." >&2
    exit 1
  fi
}

safe_filename() {
  local raw="${1%%\?*}"
  raw="${raw%%#*}"
  local name
  name="$(basename -- "$raw" | tr -cd 'A-Za-z0-9._+-')"
  [[ -z "$name" || "$name" == "." || "$name" == ".." ]] && name="custom-mod.jar"
  [[ "$name" == *.jar ]] || name="${name}.jar"
  printf '%s' "$name"
}

# Splits mods.txt into two newline-separated outputs via namerefs: slugs and custom URLs.
parse_mods_list() {
  local file="$1"
  local -n _slugs="$2"
  local -n _urls="$3"
  local -n _invalid="$4"
  local line
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    if [[ "$line" =~ ^https?:// ]]; then
      _urls+=("$line")
    elif [[ "$line" =~ ^[A-Za-z0-9_-]+$ ]]; then
      _slugs+=("$line")
    else
      _invalid+=("$line")
    fi
  done <"$file"
}

pick_mc_version() {
  echo "" >/dev/tty
  echo "Fetching Minecraft versions from Modrinth..." >/dev/tty
  local versions_raw
  versions_raw="$(api_get "$API/tag/game_version" | jq -r '[.[] | select(.version_type == "release") | .version][:8][]')" || {
    echo "Failed to fetch versions from Modrinth." >/dev/tty
    return 1
  }
  local -a versions=()
  mapfile -t versions <<<"$versions_raw"

  while true; do
    echo "" >/dev/tty
    echo "Select target Minecraft version (Fabric):" >/dev/tty
    local i
    for i in "${!versions[@]}"; do
      printf '  %d) %s\n' "$((i + 1))" "${versions[$i]}" >/dev/tty
    done
    echo "  9) Enter custom version" >/dev/tty
    echo "  0) Back" >/dev/tty

    local c
    c="$(ask "Choice: ")"
    if [[ "$c" == "0" ]]; then
      return 1
    elif [[ "$c" == "9" ]]; then
      local custom
      custom="$(ask "Minecraft version (e.g. 1.21.4): ")"
      if [[ "$custom" =~ ^[0-9A-Za-z._-]+$ ]]; then
        printf '%s' "$custom"
        return 0
      fi
      echo "Invalid version format." >/dev/tty
    elif [[ "$c" =~ ^[1-8]$ ]] && ((c <= ${#versions[@]})); then
      printf '%s' "${versions[$((c - 1))]}"
      return 0
    else
      echo "Invalid choice." >/dev/tty
    fi
  done
}

backup_and_install() {
  local stage_dir="$1"
  local do_backup="${2:-1}"
  mkdir -p "$MODS_DIR"
  shopt -s nullglob
  local -a old_jars=("$MODS_DIR"/*.jar)
  local -a new_jars=("$stage_dir"/*.jar)
  shopt -u nullglob

  if ((${#new_jars[@]} == 0)); then
    echo "No jars downloaded; $MODS_DIR left untouched."
    return 1
  fi

  if ((${#old_jars[@]} > 0)); then
    if [[ "$do_backup" == "1" ]]; then
      local backup_dir="$MC_DIR/mods-backup-$(date +%Y%m%d-%H%M%S)"
      mkdir -p "$backup_dir"
      mv -- "${old_jars[@]}" "$backup_dir/"
      echo "Backup created in: $backup_dir (${#old_jars[@]} old mod(s))"
    else
      rm -f -- "${old_jars[@]}"
      echo "Removed ${#old_jars[@]} old mod(s) without backup."
    fi
  fi

  mv -- "${new_jars[@]}" "$MODS_DIR/"
  echo "Installed ${#new_jars[@]} mod(s) into: $MODS_DIR"
}

confirm_install() {
  shopt -s nullglob
  local -a existing=("$MODS_DIR"/*.jar)
  shopt -u nullglob
  if ((${#existing[@]} > 0)); then
    echo "  1) Confirm and download (back up existing mods to $MC_DIR)" >/dev/tty
    echo "  2) Confirm and download (delete existing mods, no backup)" >/dev/tty
    echo "  0) Cancel" >/dev/tty
    case "$(ask "Choice: ")" in
      1) printf '1'; return 0 ;;
      2) printf '0'; return 0 ;;
      *) return 1 ;;
    esac
  else
    echo "  1) Confirm and download" >/dev/tty
    echo "  0) Cancel" >/dev/tty
    [[ "$(ask "Choice: ")" == "1" ]] && { printf '0'; return 0; }
    return 1
  fi
}

parent_mc_version() {
  [[ "$1" == *.*.* ]] && printf '%s' "${1%.*}" || true
}

confirm_fallback() {
  echo ""
  printf "No %s release for '%s', but found %s: %s\n" "$2" "$1" "$3" "$4"
  echo "  1) Use $3 fallback"
  echo "  2) Skip"
  [[ "$(ask "Choice: ")" == "1" ]]
}

update_existing() {
  shopt -s nullglob
  local -a jars=("$MODS_DIR"/*.jar)
  shopt -u nullglob
  if ((${#jars[@]} == 0)); then
    echo "No .jar files found in $MODS_DIR."
    return
  fi

  local mc_ver parent_ver
  mc_ver="$(pick_mc_version)" || return
  parent_ver="$(parent_mc_version "$mc_ver")"

  echo "Hashing ${#jars[@]} mod(s) and checking Modrinth for Fabric $mc_ver..."
  local -A hash_to_file=()
  local -a hashes=()
  local f h
  for f in "${jars[@]}"; do
    h="$(sha1sum "$f" | awk '{print $1}')"
    hash_to_file["$h"]="$(basename -- "$f")"
    hashes+=("$h")
  done

  local payload resp
  payload="$(printf '%s\n' "${hashes[@]}" | jq -R . | jq -s --arg ver "$mc_ver" '{hashes:., algorithm:"sha1", loaders:["fabric"], game_versions:[$ver]}')"
  resp="$(api_post "$API/version_files/update" "$payload")" || { echo "Modrinth API request failed."; return; }

  local -a dl_urls=() dl_names=() miss_hashes=() skipped=() preview=()
  local entry url fname
  for h in "${hashes[@]}"; do
    entry="$(jq -r --arg h "$h" '.[$h] // empty | ((.files[] | select(.primary == true)) // .files[0]) | "\(.url)\t\(.filename)"' <<<"$resp")"
    if [[ -n "$entry" ]]; then
      url="${entry%%$'\t'*}"
      fname="$(safe_filename "${entry#*$'\t'}")"
      dl_urls+=("$url")
      dl_names+=("$fname")
      preview+=("  [UPDATE]        ${hash_to_file[$h]} -> $fname")
    else
      miss_hashes+=("$h")
    fi
  done

  if ((${#miss_hashes[@]} > 0)); then
    local fb_resp="{}"
    if [[ -n "$parent_ver" ]]; then
      payload="$(printf '%s\n' "${miss_hashes[@]}" | jq -R . | jq -s --arg ver "$parent_ver" '{hashes:., algorithm:"sha1", loaders:["fabric"], game_versions:[$ver]}')"
      fb_resp="$(api_post "$API/version_files/update" "$payload" 2>/dev/null)" || fb_resp="{}"
    fi
    for h in "${miss_hashes[@]}"; do
      entry="$(jq -r --arg h "$h" '.[$h] // empty | ((.files[] | select(.primary == true)) // .files[0]) | "\(.url)\t\(.filename)"' <<<"$fb_resp")"
      if [[ -n "$entry" ]]; then
        url="${entry%%$'\t'*}"
        fname="$(safe_filename "${entry#*$'\t'}")"
        if confirm_fallback "${hash_to_file[$h]}" "$mc_ver" "$parent_ver" "$fname"; then
          dl_urls+=("$url")
          dl_names+=("$fname")
          preview+=("  [FALLBACK $parent_ver] ${hash_to_file[$h]} -> $fname")
          continue
        fi
      fi
      skipped+=("${hash_to_file[$h]}")
      preview+=("  [SKIP]          ${hash_to_file[$h]}")
    done
  fi

  echo ""
  echo "=== Update Preview (Fabric $mc_ver) ==="
  printf '%s\n' "${preview[@]}"

  if ((${#dl_urls[@]} == 0)); then
    echo "No updates selected for Fabric $mc_ver."
    return
  fi

  echo ""
  echo "Ready to download ${#dl_urls[@]} mod(s) (${#skipped[@]} skipped)."
  local do_backup
  do_backup="$(confirm_install)" || { echo "Cancelled."; return; }

  local stage_dir="$TMP_DIR/stage-$$-$RANDOM"
  mkdir -p "$stage_dir"
  local i
  for i in "${!dl_urls[@]}"; do
    printf 'Downloading %s...\n' "${dl_names[$i]}"
    curl -fsSL -H "User-Agent: $UA" -o "$stage_dir/${dl_names[$i]}" "${dl_urls[$i]}" || echo "  Failed: ${dl_names[$i]}" >&2
  done
  backup_and_install "$stage_dir" "$do_backup"
}

install_from_list() {
  local src
  src="$(ask "Path or URL to mods.txt: ")"
  [[ -z "$src" ]] && return

  local list_file="$TMP_DIR/mods-list.txt"
  if [[ "$src" =~ ^https?:// ]]; then
    echo "Fetching $src..."
    curl -fsSL -o "$list_file" "$src" || { echo "Failed to download $src."; return; }
  else
    src="${src/#\~/$HOME}"
    [[ -r "$src" ]] || { echo "Cannot read file: $src"; return; }
    cp -- "$src" "$list_file"
  fi

  local -a slugs=() custom_urls=() invalid=()
  parse_mods_list "$list_file" slugs custom_urls invalid
  if ((${#slugs[@]} == 0 && ${#custom_urls[@]} == 0)); then
    echo "No valid mod slugs or URLs found in $src."
    return
  fi

  local mc_ver="" parent_ver=""
  if ((${#slugs[@]} > 0)); then
    mc_ver="$(pick_mc_version)" || return
    parent_ver="$(parent_mc_version "$mc_ver")"
  fi

  local -a dl_urls=() dl_names=() dl_tags=() skipped=()
  local s url fname entry
  # shortcut: sequential per-slug API calls; switch to batch /projects lookup if lists exceed ~50 mods
  for s in "${slugs[@]}"; do
    entry="$(api_get "$API/project/$s/version?loaders=%5B%22fabric%22%5D&game_versions=%5B%22$mc_ver%22%5D" 2>/dev/null \
      | jq -r '.[0] // empty | ((.files[] | select(.primary == true)) // .files[0]) | "\(.url)\t\(.filename)"')" || entry=""
    if [[ -n "$entry" ]]; then
      url="${entry%%$'\t'*}"
      fname="$(safe_filename "${entry#*$'\t'}")"
      dl_urls+=("$url")
      dl_names+=("$fname")
      dl_tags+=("MODRINTH")
      continue
    fi
    if [[ -n "$parent_ver" ]]; then
      entry="$(api_get "$API/project/$s/version?loaders=%5B%22fabric%22%5D&game_versions=%5B%22$parent_ver%22%5D" 2>/dev/null \
        | jq -r '.[0] // empty | ((.files[] | select(.primary == true)) // .files[0]) | "\(.url)\t\(.filename)"')" || entry=""
      if [[ -n "$entry" ]]; then
        url="${entry%%$'\t'*}"
        fname="$(safe_filename "${entry#*$'\t'}")"
        if confirm_fallback "$s" "$mc_ver" "$parent_ver" "$fname"; then
          dl_urls+=("$url")
          dl_names+=("$fname")
          dl_tags+=("FALLBACK $parent_ver")
          continue
        fi
      fi
    fi
    skipped+=("$s")
  done

  echo ""
  echo "=== Install Preview ${mc_ver:+(Fabric $mc_ver)} ==="
  local i
  for i in "${!dl_names[@]}"; do
    printf '  [%s] %s\n' "${dl_tags[$i]}" "${dl_names[$i]}"
  done
  for s in "${skipped[@]}"; do
    printf '  [MISSING]  %s (no Fabric %s release found)\n' "$s" "$mc_ver"
  done
  for s in "${invalid[@]}"; do
    printf '  [IGNORED]  %s (invalid entry)\n' "$s"
  done

  if ((${#custom_urls[@]} > 0)); then
    echo ""
    echo "WARNING: mods.txt contains ${#custom_urls[@]} custom URL(s)."
    echo "  These are NOT verified by Modrinth or checked for Minecraft/Fabric compatibility:"
    for url in "${custom_urls[@]}"; do
      printf '  [CUSTOM URL] %s\n' "$url"
    done
  fi

  if ((${#dl_urls[@]} == 0 && ${#custom_urls[@]} == 0)); then
    echo "Nothing to download."
    return
  fi

  echo ""
  local do_backup
  do_backup="$(confirm_install)" || { echo "Cancelled."; return; }

  local stage_dir="$TMP_DIR/stage-$$-$RANDOM"
  mkdir -p "$stage_dir"
  for i in "${!dl_urls[@]}"; do
    printf 'Downloading %s...\n' "${dl_names[$i]}"
    curl -fsSL -H "User-Agent: $UA" -o "$stage_dir/${dl_names[$i]}" "${dl_urls[$i]}" || echo "  Failed: ${dl_names[$i]}" >&2
  done
  for url in "${custom_urls[@]}"; do
    fname="$(safe_filename "$url")"
    printf 'Downloading custom mod %s...\n' "$fname"
    curl -fsSL -o "$stage_dir/$fname" "$url" || echo "  WARNING: failed to download custom URL: $url" >&2
  done
  backup_and_install "$stage_dir" "$do_backup"
}

generate_mods_txt() {
  shopt -s nullglob
  local -a jars=("$MODS_DIR"/*.jar)
  shopt -u nullglob
  if ((${#jars[@]} == 0)); then
    echo "No .jar files found in $MODS_DIR."
    return
  fi

  local out
  out="$(ask "Output file [./mods.txt]: ")"
  out="${out:-./mods.txt}"
  out="${out/#\~/$HOME}"

  if [[ -e "$out" ]]; then
    echo "File already exists: $out"
    echo "  1) Overwrite"
    echo "  0) Cancel"
    [[ "$(ask "Choice: ")" == "1" ]] || { echo "Cancelled."; return; }
  fi

  echo "Identifying ${#jars[@]} mod(s) via Modrinth..."
  local -A hash_to_file=()
  local -a hashes=()
  local f h
  for f in "${jars[@]}"; do
    h="$(sha1sum "$f" | awk '{print $1}')"
    hash_to_file["$h"]="$(basename -- "$f")"
    hashes+=("$h")
  done

  local payload resp ids_json slugs_raw
  payload="$(printf '%s\n' "${hashes[@]}" | jq -R . | jq -s '{hashes:., algorithm:"sha1"}')"
  resp="$(api_post "$API/version_files" "$payload")" || { echo "Modrinth API request failed."; return; }

  ids_json="$(jq -c '[.[].project_id] | unique' <<<"$resp")"
  slugs_raw=""
  if [[ "$ids_json" != "[]" ]]; then
    local encoded_ids
    encoded_ids="$(jq -rn --arg s "$ids_json" '$s|@uri')"
    slugs_raw="$(api_get "$API/projects?ids=$encoded_ids" | jq -r '.[].slug' | sort -u)" || { echo "Failed to resolve project slugs."; return; }
  fi

  local -a unknown=()
  for h in "${hashes[@]}"; do
    jq -e --arg h "$h" 'has($h)' <<<"$resp" >/dev/null || unknown+=("${hash_to_file[$h]}")
  done

  {
    echo "# Generated from $MODS_DIR on $(date +%Y-%m-%d)"
    [[ -n "$slugs_raw" ]] && printf '%s\n' "$slugs_raw"
    if ((${#unknown[@]} > 0)); then
      echo ""
      echo "# Not found on Modrinth (replace with a direct .jar URL if needed):"
      for f in "${unknown[@]}"; do
        printf '# %s\n' "$f"
      done
    fi
  } >"$out"

  echo "Wrote $out ($(grep -cvE '^[[:space:]]*(#|$)' "$out" || true) Modrinth mod(s), ${#unknown[@]} unrecognized)."
}

change_mods_dir() {
  local dir
  dir="$(ask "New mods folder [$MODS_DIR]: ")"
  [[ -z "$dir" ]] && return
  MODS_DIR="${dir/#\~/$HOME}"
}

main() {
  check_deps
  TMP_DIR="$(mktemp -d)"

  while true; do
    shopt -s nullglob
    local -a jars=("$MODS_DIR"/*.jar)
    shopt -u nullglob

    echo ""
    echo "=== Fabric Mod Updater ==="
    echo "Mods folder: $MODS_DIR (${#jars[@]} .jar file(s))"
    echo "  1) Update existing mods (auto-detect via Modrinth)"
    echo "  2) Install mods from mods.txt (URL or local file)"
    echo "  3) Generate mods.txt from current mods folder"
    echo "  4) Change mods folder"
    echo "  0) Exit"

    case "$(ask "Choice: ")" in
      1) update_existing ;;
      2) install_from_list ;;
      3) generate_mods_txt ;;
      4) change_mods_dir ;;
      0) exit 0 ;;
      *) echo "Invalid choice." ;;
    esac
  done
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "$0" ]]; then
  main
fi
