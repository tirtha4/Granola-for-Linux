#!/usr/bin/env bash
# Remove the Granola install created by granola-linux.sh, and the automatic
# update timer and files of granola-update.sh.
# Your notes database in ~/.config/Granola is left alone unless you pass --purge.
set -euo pipefail

INSTALL_DIR="${INSTALL_DIR:-$HOME/Applications/granola}"
DESKTOP_FILE="${DESKTOP_FILE:-$HOME/.local/share/applications/granola.desktop}"
DATA_DIR="$HOME/.config/Granola"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
UPDATE_STATE="${XDG_STATE_HOME:-$HOME/.local/state}/granola-linux"
UPDATE_CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/granola-linux"

echo "This will remove:"
echo "  $INSTALL_DIR"
for d in "$INSTALL_DIR-next" "$INSTALL_DIR-prev" "$UPDATE_STATE" "$UPDATE_CACHE"; do
  [[ -e "$d" ]] && echo "  $d"
done
echo "  $DESKTOP_FILE"
[[ -e "$UNIT_DIR/granola-update.timer" ]] && echo "  the granola-update timer ($UNIT_DIR/granola-update.{timer,service})"
[[ "${1:-}" == "--purge" ]] && echo "  $DATA_DIR  (local notes cache and login)"
read -rp "Continue? [y/N] " reply
[[ "$reply" =~ ^[Yy]$ ]] || { echo "Cancelled."; exit 0; }

if [[ -e "$UNIT_DIR/granola-update.timer" || -e "$UNIT_DIR/granola-update.service" ]]; then
  systemctl --user disable --now granola-update.timer 2>/dev/null || true
  rm -f "$UNIT_DIR/granola-update.timer" "$UNIT_DIR/granola-update.service"
  systemctl --user daemon-reload 2>/dev/null || true
fi

pkill -f "^$INSTALL_DIR/electron" 2>/dev/null || true
sleep 1
rm -rf "$INSTALL_DIR" "$INSTALL_DIR-next" "$INSTALL_DIR-prev" "$UPDATE_STATE" "$UPDATE_CACHE" "$DESKTOP_FILE"
[[ "${1:-}" == "--purge" ]] && rm -rf "$DATA_DIR"

command -v update-desktop-database >/dev/null && update-desktop-database "$(dirname "$DESKTOP_FILE")" 2>/dev/null || true
echo "Done."
