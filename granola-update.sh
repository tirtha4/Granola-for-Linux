#!/usr/bin/env bash
# Keep the Linux build of Granola up to date.
#
# Checks Granola's macOS update feed, downloads the newer .dmg, builds it with
# granola-linux.sh into a staging folder next to the install, and swaps it in
# when Granola is closed. While Granola is open the staged build waits, and a
# later run swaps it in without rebuilding. The previous install is kept as
# granola-prev for rollback.
#
# Meant to run from the systemd user timer (see --install-timer): every hour
# from 19:00 to 23:00, and a "done today" stamp makes it act once a day.
#
#   granola-update.sh                  update if needed (once a day)
#   granola-update.sh --force          ignore the 19:00 start and the "done today" stamp
#   granola-update.sh --check          print installed and latest versions, change nothing
#   granola-update.sh --install-timer  install and start the systemd user timer
#   granola-update.sh --uninstall-timer
set -euo pipefail

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
REPO_DIR="$(dirname "$SELF")"

APPS_DIR="${APPS_DIR:-$HOME/Applications}"
CURRENT="$APPS_DIR/granola"
NEXT="$APPS_DIR/granola-next"
PREV="$APPS_DIR/granola-prev"
STATE_DIR="${STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/granola-linux}"
DL_DIR="${DL_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/granola-linux}"
BUILDER="${GRANOLA_BUILDER:-$REPO_DIR/granola-linux.sh}"
FEED_URL="${GRANOLA_FEED_URL:-https://api.granola.ai/v1/check-for-update/latest-mac.yml}"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"

DONE_STAMP="$STATE_DIR/done-date"        # YYYY-MM-DD of the last run that finished the job
STAGED_MARK="$STATE_DIR/staged-version"  # version of the ready build in $NEXT
TODAY="$(date +%F)"
NOW_HOUR="$((10#$(date +%H)))"
# Runs before this hour do nothing (without --force). systemd catches up a
# calendar timer that elapsed during suspend as soon as the machine resumes,
# so a laptop put to sleep before 19:00 would otherwise update the next morning.
FROM_HOUR="${GRANOLA_UPDATE_FROM_HOUR:-19}"

log()  { printf '%s\n' "$*"; }
fail() { log "error: $*" >&2; notify critical "Granola update failed" "$*"; exit 1; }

# A notification is a courtesy: no notify-send, no DBus session, or a hung
# notification daemon must not fail the run.
notify() {
  local urgency="$1" title="$2" body="$3"
  command -v notify-send >/dev/null 2>&1 || return 0
  timeout 10 notify-send --app-name=Granola --urgency="$urgency" "$title" "$body" >/dev/null 2>&1 || true
}

# Version string of an install, read from package.json inside resources/app.asar.
# Asar layout: uint32 LE at 4 = header pickle size (file data starts at 8 + it),
# uint32 LE at 12 = header JSON length, header JSON at 16.
install_version() {
  local asar="$1/resources/app.asar"
  [[ -f "$asar" ]] || return 1
  node -e '
    const fs = require("fs");
    const fd = fs.openSync(process.argv[1], "r");
    const head = Buffer.alloc(16);
    fs.readSync(fd, head, 0, 16, 0);
    const json = Buffer.alloc(head.readUInt32LE(12));
    fs.readSync(fd, json, 0, json.length, 16);
    const entry = JSON.parse(json.toString("utf8")).files["package.json"];
    const data = Buffer.alloc(entry.size);
    fs.readSync(fd, data, 0, entry.size, 8 + head.readUInt32LE(4) + Number(entry.offset));
    process.stdout.write(JSON.parse(data.toString("utf8")).version);
  ' "$asar" 2>/dev/null
}

# Sets LATEST and RELEASE_BASE (the feed's folder URL after redirects).
fetch_latest() {
  local feed effective
  feed="$(mktemp)"
  effective="$(curl -fsSL --proto =https --proto-redir =https --max-time 60 -w '%{url_effective}' -o "$feed" "$FEED_URL")" \
    || { rm -f "$feed"; fail "could not read the update feed $FEED_URL"; }
  LATEST="$(sed -n 's/^version:[[:space:]]*//p' "$feed" | tr -d "\"' \r" | head -1)"
  rm -f "$feed"
  [[ "$LATEST" =~ ^[0-9]+(\.[0-9]+)+$ ]] || fail "unexpected version '$LATEST' in the update feed"
  RELEASE_BASE="${effective%/*}"
  # The feed redirects to Granola's CDN; refuse any other host before
  # downloading a build from it. The feed publishes no checksum for the .dmg
  # (only for the .zip), so HTTPS to a known host is the integrity guarantee.
  [[ "$RELEASE_BASE" =~ ^https://(dr2v7l5emb758\.cloudfront\.net|api\.granola\.ai)/[0-9.]+$ ]] \
    || fail "update feed redirected to an unexpected location: $RELEASE_BASE"
}

# True when $1 is a strictly higher version than $2.
version_gt() {
  [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" == "$1" ]]
}

granola_running() {
  pgrep -f "^$CURRENT/electron" >/dev/null 2>&1
}

staged_ready() {
  [[ -f "$STAGED_MARK" && "$(cat "$STAGED_MARK")" == "$1" && -d "$NEXT" ]] \
    && [[ "$(install_version "$NEXT" || true)" == "$1" ]]
}

download_dmg() {
  local ver="$1" name url
  name="Granola-$ver-mac-universal.dmg"
  url="$RELEASE_BASE/$name"
  DMG="$DL_DIR/$name"
  mkdir -p "$DL_DIR"
  if [[ -f "$DMG" ]]; then
    log "using cached $DMG"
  else
    log "downloading $url"
    curl -fL --proto =https --proto-redir =https --retry 3 --max-time 1800 --no-progress-meter -o "$DMG.part" "$url" \
      || { rm -f "$DMG.part"; fail "download failed: $url"; }
    mv "$DMG.part" "$DMG"
  fi
  find "$DL_DIR" -maxdepth 1 -name 'Granola-*.dmg*' ! -name "$name" -delete
}

build_next() {
  local ver="$1" built
  rm -f "$STAGED_MARK"
  log "building Granola $ver into $NEXT"
  # SKIP_DESKTOP=1 leaves the desktop entry and the granola:// handler alone:
  # they point at $CURRENT, which is where this build ends up. DESKTOP_FILE is
  # redirected too, so the real entry is never pointed at $NEXT.
  if ! INSTALL_DIR="$NEXT" SKIP_DESKTOP=1 DESKTOP_FILE="$STATE_DIR/staging.desktop" \
       bash "$BUILDER" "$DMG"; then
    rm -rf "$NEXT"
    fail "the build of Granola $ver failed; the installed version is untouched (see journalctl --user -u granola-update)"
  fi
  built="$(install_version "$NEXT" || true)"
  if [[ "$built" != "$ver" ]]; then
    rm -rf "$NEXT"
    fail "the build reports version '${built:-?}' instead of $ver; the installed version is untouched"
  fi
  printf '%s\n' "$ver" > "$STAGED_MARK"
  log "Granola $ver is staged in $NEXT"
}

swap_in() {
  local ver="$1"
  log "installing Granola $ver"
  rm -rf "$PREV"
  mv "$CURRENT" "$PREV" || fail "could not move $CURRENT to $PREV; the update stays staged"
  if ! mv "$NEXT" "$CURRENT"; then
    mv "$PREV" "$CURRENT"
    fail "could not move $NEXT to $CURRENT; the previous version was put back"
  fi
  rm -f "$STAGED_MARK"
  log "Granola $ver installed; the previous version is kept in $PREV"
}

mark_done() { printf '%s\n' "$TODAY" > "$DONE_STAMP"; }

install_timer() {
  local src="$REPO_DIR/systemd"
  mkdir -p "$UNIT_DIR"
  sed "s|@GRANOLA_UPDATE@|$SELF|g" "$src/granola-update.service" > "$UNIT_DIR/granola-update.service"
  cp "$src/granola-update.timer" "$UNIT_DIR/granola-update.timer"
  systemctl --user daemon-reload
  systemctl --user enable --now granola-update.timer
  log "timer installed: $UNIT_DIR/granola-update.timer"
  systemctl --user list-timers granola-update.timer --no-pager
}

uninstall_timer() {
  systemctl --user disable --now granola-update.timer 2>/dev/null || true
  rm -f "$UNIT_DIR/granola-update.timer" "$UNIT_DIR/granola-update.service"
  systemctl --user daemon-reload
  log "timer removed"
}

check() {
  local installed staged=""
  installed="$(install_version "$CURRENT" || echo none)"
  fetch_latest
  [[ -f "$STAGED_MARK" ]] && staged="$(cat "$STAGED_MARK")"
  log "installed: $installed"
  log "latest:    $LATEST"
  if [[ -n "$staged" ]]; then
    log "staged:    $staged ($( staged_ready "$staged" && echo "ready in $NEXT" || echo "marker only, $NEXT missing or different" ))"
  fi
  log "last done: $(cat "$DONE_STAMP" 2>/dev/null || echo never)"
  if [[ "$installed" == none ]]; then
    log "status:    not installed"
  elif version_gt "$LATEST" "$installed"; then
    log "status:    update available"
  else
    log "status:    up to date"
  fi
}

update() {
  local force="$1" installed
  if [[ "$force" != 1 ]] && (( NOW_HOUR < FROM_HOUR )); then
    log "updates run from $FROM_HOUR:00, nothing to do now (use --force to run anyway)"
    exit 0
  fi
  mkdir -p "$STATE_DIR" "$APPS_DIR"
  exec 9>"$STATE_DIR/update.lock"
  flock -n 9 || { log "another update is running, nothing to do"; exit 0; }

  # A swap cut short between its two renames (power loss, kill) leaves no
  # $CURRENT: finish it if the staged build is there, else put the old one back.
  if [[ ! -e "$CURRENT" && -d "$PREV" ]]; then
    if [[ -d "$NEXT" && -f "$STAGED_MARK" ]]; then
      mv "$NEXT" "$CURRENT"; rm -f "$STAGED_MARK"
      log "finished an interrupted install: $NEXT moved to $CURRENT"
    else
      mv "$PREV" "$CURRENT"
      log "restored $CURRENT from $PREV after an interrupted install"
    fi
  fi

  if [[ "$force" != 1 && "$(cat "$DONE_STAMP" 2>/dev/null || true)" == "$TODAY" ]]; then
    log "already checked today ($TODAY), nothing to do (use --force to run anyway)"
    exit 0
  fi

  installed="$(install_version "$CURRENT" || true)"
  [[ -n "$installed" ]] || fail "no Granola install found in $CURRENT; run granola-linux.sh once first"
  fetch_latest
  log "installed $installed, latest $LATEST"

  if ! version_gt "$LATEST" "$installed"; then
    log "Granola is up to date"
    # A build this script staged that is no longer newer than the install is
    # dead weight. A $NEXT without the marker is left alone.
    if [[ -f "$STAGED_MARK" ]]; then rm -rf "$NEXT"; rm -f "$STAGED_MARK"; fi
    mark_done
    exit 0
  fi

  if staged_ready "$LATEST"; then
    log "Granola $LATEST is already built in $NEXT"
  else
    download_dmg "$LATEST"
    build_next "$LATEST"
    if granola_running; then
      notify normal "Granola $LATEST is ready" \
        "Quit Granola; the update installs at the next hourly check (19:00 to 23:00)."
    fi
  fi

  if granola_running; then
    log "Granola is running: the update stays staged and a later run installs it"
    exit 0
  fi

  swap_in "$LATEST"
  mark_done
  notify normal "Granola updated to $LATEST" "Previous version $installed is kept in $PREV."
}

case "${1:-}" in
  "")                update 0 ;;
  --force)           update 1 ;;
  --check)           check ;;
  --install-timer)   install_timer ;;
  --uninstall-timer) uninstall_timer ;;
  -h|--help)         sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "$SELF" ;;
  *)                 log "unknown option: $1 (try --help)" >&2; exit 2 ;;
esac
