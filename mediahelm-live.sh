#!/bin/bash
# MediaHelm Live — Operations menu (QNAP / any Docker host)
#
# Install, update (with backup + automatic rollback), migrate from Tunaar,
# back up / restore config, view logs and status. Settings and your licence key
# live in the /config mount and are preserved across every update.
#
# Interactive:   ./mediahelm-live.sh
# Unattended:    ./mediahelm-live.sh update        (see: ./mediahelm-live.sh help)
# Get / refresh: curl -fsSL -o mediahelm-live.sh \
#                  https://munerisuk.github.io/mediahelm-live-docs/mediahelm-live.sh
#
# Copyright (C) 2026 Muneris Management Ltd
# SPDX-License-Identifier: LicenseRef-Proprietary
set -u

MENU_VERSION="2.3"
IMAGE="${MHL_IMAGE:-ghcr.io/munerisuk/mediahelm-live:latest}"
NAME="${MHL_NAME:-mediahelm-live}"
OLD_NAME="${MHL_OLD_NAME:-tunaar}"
PORT="${MHL_PORT:-5004}"
DOCS_URL="${MHL_DOCS_URL:-https://munerisuk.github.io/mediahelm-live-docs}"
SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
BACKUP_DIR="${MHL_BACKUP_DIR:-$(dirname "$SELF")/mediahelm-backups}"
HEALTH_TRIES="${MHL_HEALTH_TRIES:-30}"
HEALTH_SLEEP="${MHL_HEALTH_SLEEP:-2}"
ASSUME_YES="${MHL_ASSUME_YES:-0}"
WATCHTOWER="watchtower-mediahelm-live"

# ---- colours (only on a real terminal) ---------------------------------------
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_O=$'\e[38;5;208m'; C_G=$'\e[32m'; C_R=$'\e[31m'; C_Y=$'\e[33m'
  C_D=$'\e[2m'; C_B=$'\e[1m'; C_0=$'\e[0m'
else
  C_O=""; C_G=""; C_R=""; C_Y=""; C_D=""; C_B=""; C_0=""
fi

# ---- locate docker (Container Station often isn't on PATH) -------------------
DOCKER=""
if command -v docker >/dev/null 2>&1; then
  DOCKER="$(command -v docker)"
else
  for c in /share/CACHEDEV1_DATA/.qpkg/container-station/bin/docker \
           /share/*/.qpkg/container-station/bin/docker /usr/local/bin/docker; do
    [ -x "$c" ] && DOCKER="$c" && break
  done
fi
[ -z "$DOCKER" ] && { echo "ERROR: docker not found. Is Container Station running?"; exit 1; }
d() { "$DOCKER" "$@"; }

# ---- helpers -----------------------------------------------------------------
ok()   { echo "${C_G}✓${C_0} $*"; }
warn() { echo "${C_Y}!${C_0} $*"; }
err()  { echo "${C_R}✗${C_0} $*"; }

exists()  { d inspect "$1" >/dev/null 2>&1; }
running() { [ "$(d inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = "true" ]; }
target()  { if exists "$NAME"; then echo "$NAME"; elif exists "$OLD_NAME"; then echo "$OLD_NAME"; fi; }

# /config mount of a container: volume name (named volume) or host path (bind).
config_mount() {
  d inspect "$1" --format \
  '{{range .Mounts}}{{if eq .Destination "/config"}}{{if eq .Type "volume"}}{{.Name}}{{else}}{{.Source}}{{end}}{{end}}{{end}}' 2>/dev/null
}

server_ips() {  # works on BusyBox (QNAP): no paste, often no `hostname -I` or `ip`
  local ips
  ips="$(hostname -I 2>/dev/null)"
  [ -z "$ips" ] && ips="$(ip -4 -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1)"
  [ -z "$ips" ] && ips="$(ifconfig 2>/dev/null | awk '/inet /{sub("addr:","",$2); print $2}')"
  # shellcheck disable=SC2086  # unquoted on purpose: one address per word
  printf '%s\n' $ips | grep -E '^[0-9]+\.' | grep -v '^127\.' |
    awk '/^192\.168\./{print "0 " $0; next} /^10\./{print "1 " $0; next} {print "2 " $0}' |
    sort -s -k1,1 | cut -d' ' -f2 | awk 'NR>1{printf ", "} {printf "%s", $0} END{print ""}'
}
first_ip() { local i; i="$(server_ips | cut -d, -f1)"; echo "${i:-<server-ip>}"; }

installed_version() {
  curl -fs --max-time 3 "http://127.0.0.1:$PORT/healthz" 2>/dev/null |
    sed -n 's/.*"version": *"\([^"]*\)".*/\1/p'
}
LATEST_CACHE=""
latest_version() {
  [ -z "$LATEST_CACHE" ] &&
    LATEST_CACHE="$(curl -fs --max-time 4 "$DOCS_URL/version.txt" 2>/dev/null | head -1 | tr -d '[:space:]')"
  echo "$LATEST_CACHE"
}

health_wait() {
  local i=0
  while [ "$i" -lt "$HEALTH_TRIES" ]; do
    curl -fs --max-time 3 "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1 && return 0
    i=$((i + 1)); sleep "$HEALTH_SLEEP"
  done
  return 1
}

confirm() {  # confirm "question" — defaults to No; never auto-yes without a terminal
  [ "$ASSUME_YES" = "1" ] && return 0
  [ -t 0 ] || return 1
  local a; read -r -p "$1 [y/N] " a; case "$a" in y|Y|yes|YES) return 0;; esac; return 1
}

run_container() {  # run_container <config-mount> <image>
  d run -d --name "$NAME" --restart unless-stopped --network host \
       -v "$1:/config" "$2" >/dev/null
}

# Archive a container's /config into $BACKUP_DIR (uses the container's own image).
backup_config() {
  local c="$1" src img file
  src="$(config_mount "$c")"; [ -z "$src" ] && { err "No /config mount found on '$c'."; return 1; }
  img="$(d inspect -f '{{.Image}}' "$c" 2>/dev/null)"
  mkdir -p "$BACKUP_DIR" || { err "Can't create $BACKUP_DIR"; return 1; }
  file="mhl-config-$(date +%Y%m%d-%H%M%S).tgz"
  if d run --rm --entrypoint tar -v "$src:/config" -v "$BACKUP_DIR:/backup" "$img" \
       czf "/backup/$file" -C /config . ; then
    ok "Config backed up → $BACKUP_DIR/$file"
  else
    err "Backup failed."; return 1
  fi
}

# ---- actions -----------------------------------------------------------------
do_update() {
  local src old
  if exists "$NAME"; then src="$(config_mount "$NAME")"
  elif exists "$OLD_NAME"; then warn "Only the old '$OLD_NAME' container exists — use Migrate first."; return 1
  else warn "Nothing installed yet — use First-time setup."; return 1; fi
  [ -z "$src" ] && { err "Couldn't find the /config mount — aborting."; return 1; }

  backup_config "$NAME" || { err "Not updating without a backup."; return 1; }
  old="$(d inspect -f '{{.Image}}' "$NAME" 2>/dev/null)"
  [ -n "$old" ] && d tag "$old" "$NAME:rollback"
  echo "Pulling $IMAGE ..."
  d pull "$IMAGE" || { err "Pull failed — nothing changed."; return 1; }
  d rm -f "$NAME" >/dev/null 2>&1
  run_container "$src" "$IMAGE"
  echo "Waiting for MediaHelm Live to come up ..."
  if health_wait; then
    ok "Updated to $(installed_version || echo latest). Dashboard: http://$(first_ip):$PORT"
    LATEST_CACHE=""
    return 0
  fi
  err "New version didn't pass its health check."
  d rm -f "$NAME" >/dev/null 2>&1
  run_container "$src" "$NAME:rollback"
  warn "Rolled back to the previous version. Your config is untouched."
  return 1
}

do_install() {
  if exists "$NAME"; then warn "'$NAME' already exists — use Update."; return 1; fi
  if exists "$OLD_NAME"; then warn "Old '$OLD_NAME' found — use Migrate to keep your settings."; return 1; fi
  local mount="mediahelm-live-config" m
  if [ -t 0 ] && [ "$ASSUME_YES" != "1" ]; then
    read -r -p "Config location — named volume or host path [$mount]: " m; mount="${m:-$mount}"
  fi
  d pull "$IMAGE" || { err "Pull failed."; return 1; }
  run_container "$mount" "$IMAGE" || { err "Couldn't start the container."; return 1; }
  health_wait && ok "Installed. Open http://$(first_ip):$PORT to finish setup." \
              || warn "Started, but not answering yet — check Logs."
}

do_migrate() {
  if exists "$NAME"; then warn "'$NAME' already exists — use Update."; return 1; fi
  exists "$OLD_NAME" || { warn "No '$OLD_NAME' container found — use First-time setup."; return 1; }
  local src; src="$(config_mount "$OLD_NAME")"
  [ -z "$src" ] && { err "Couldn't read $OLD_NAME's /config — aborting to protect it."; return 1; }
  echo "Found Tunaar config: $src"
  confirm "Move to MediaHelm Live, keeping all settings and your licence?" || { echo "Cancelled."; return 1; }
  backup_config "$OLD_NAME" || return 1
  d pull "$IMAGE" || { err "Pull failed — Tunaar left as it was."; return 1; }
  d stop "$OLD_NAME" >/dev/null 2>&1            # free the port first
  if run_container "$src" "$IMAGE" && health_wait; then
    d rm -f "$OLD_NAME" >/dev/null 2>&1
    exists watchtower-tunaar && d rm -f watchtower-tunaar >/dev/null 2>&1
    ok "Migrated. Settings & licence preserved. Dashboard: http://$(first_ip):$PORT"
  else
    err "New container didn't come up — restoring Tunaar."
    d rm -f "$NAME" >/dev/null 2>&1; d start "$OLD_NAME" >/dev/null 2>&1
    return 1
  fi
}

do_rollback() {
  exists "$NAME" || { warn "Not installed."; return 1; }
  d image inspect "$NAME:rollback" >/dev/null 2>&1 || { warn "No previous version saved yet (one is kept on each update)."; return 1; }
  confirm "Roll back to the version before the last update?" || { echo "Cancelled."; return 1; }
  local src; src="$(config_mount "$NAME")"
  d rm -f "$NAME" >/dev/null 2>&1
  run_container "$src" "$NAME:rollback" && health_wait && ok "Rolled back." || warn "Rolled back, but not answering yet — check Logs."
}

do_restore() {
  local t; t="$(target)"; [ -z "$t" ] && { warn "Not installed."; return 1; }
  local file="${1:-}"
  if [ -z "$file" ]; then
    ls -1t "$BACKUP_DIR"/mhl-config-*.tgz 2>/dev/null | head -10 | nl -w2 -s') ' || true
    [ -t 0 ] || { warn "Pass a backup file: restore <file>"; return 1; }
    local n; read -r -p "Restore which number? " n
    file="$(ls -1t "$BACKUP_DIR"/mhl-config-*.tgz 2>/dev/null | sed -n "${n}p")"
  fi
  [ -f "$file" ] || { err "Backup not found: ${file:-none}"; return 1; }
  confirm "Replace current config with $(basename "$file")? (a safety backup is taken first)" || { echo "Cancelled."; return 1; }
  backup_config "$t" || return 1
  local src img; src="$(config_mount "$t")"; img="$(d inspect -f '{{.Image}}' "$t")"
  d stop "$t" >/dev/null 2>&1
  d run --rm --entrypoint sh -v "$src:/config" -v "$(dirname "$file"):/backup" "$img" \
    -c "find /config -mindepth 1 -delete && tar xzf '/backup/$(basename "$file")' -C /config" \
    && ok "Restored $(basename "$file")." || err "Restore failed."
  d start "$t" >/dev/null 2>&1
}

do_version() {
  local i l; i="$(installed_version)"; l="$(latest_version)"
  echo "Installed : ${i:-not running}"
  echo "Latest    : ${l:-unknown (offline?)}"
  if [ -n "$i" ] && [ -n "$l" ]; then
    [ "$i" = "$l" ] && ok "Up to date." || echo "${C_Y}⬆ Update available${C_0} — choose 2) Update."
  fi
}

do_status() {
  local n found=""
  for n in "$NAME" "$OLD_NAME"; do
    exists "$n" || continue; found=1
    printf "%-15s %s\n" "$n" "$(d inspect -f '{{.State.Status}}  image={{.Config.Image}}' "$n" 2>/dev/null)"
    printf "%-15s config: %s\n" "" "$(config_mount "$n")"
  done
  [ -z "$found" ] && { warn "No MediaHelm Live / Tunaar container found."; return 1; }
  health_check_line
  do_version
}
health_check_line() {
  if curl -fs --max-time 3 "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1; then ok "Health check: answering on port $PORT"
  else err "Health check: not answering on port $PORT"; fi
}

do_logs()    { local t; t="$(target)"; [ -z "$t" ] && { warn "Not installed."; return 1; }; echo "Ctrl-C to stop."; d logs -f --tail 100 "$t"; }
do_logs200() { local t; t="$(target)"; [ -z "$t" ] && { warn "Not installed."; return 1; }; d logs --tail 200 "$t"; }
do_start()   { local t; t="$(target)"; [ -n "$t" ] && d start "$t" >/dev/null && ok "Started $t."; }
do_stop()    { local t; t="$(target)"; [ -n "$t" ] && d stop "$t" >/dev/null && ok "Stopped $t."; }
do_restart() { local t; t="$(target)"; [ -n "$t" ] && d restart "$t" >/dev/null && ok "Restarted $t."; }

do_autoupdate() {
  if exists "$WATCHTOWER"; then
    confirm "Automatic daily updates are ON. Turn them off?" && d rm -f "$WATCHTOWER" >/dev/null && ok "Auto-update off."
  else
    local t; t="$(target)"; [ -z "$t" ] && { warn "Install first."; return 1; }
    d run -d --name "$WATCHTOWER" --restart unless-stopped \
      -v /var/run/docker.sock:/var/run/docker.sock \
      containrrr/watchtower --cleanup --interval 86400 "$t" >/dev/null && ok "Auto-update on (checks daily)."
  fi
}

do_connect() {
  local ip; ip="$(first_ip)"
  echo "Dashboard      : http://$ip:$PORT"
  echo "Plex           : Settings → Live TV & DVR → add device ${C_B}$ip:$PORT${C_0}, guide ${C_B}http://$ip:$PORT/epg.xml${C_0}"
  echo "Emby/Jellyfin  : tuner ${C_B}http://$ip:$PORT/lineup.json${C_0}, guide ${C_B}http://$ip:$PORT/epg.xml${C_0}"
}

do_prune() { confirm "Remove unused Docker images to free space?" && d image prune -f; }

do_self_update() {
  local tmp; tmp="$(mktemp)"
  curl -fsSL --max-time 20 -o "$tmp" "$DOCS_URL/mediahelm-live.sh" || { err "Download failed."; rm -f "$tmp"; return 1; }
  bash -n "$tmp" || { err "Downloaded menu failed a syntax check — keeping the current one."; rm -f "$tmp"; return 1; }
  cat "$tmp" > "$SELF" && rm -f "$tmp" && chmod +x "$SELF"
  ok "Menu updated — restarting it."; exec bash "$SELF"
}

do_uninstall() {
  exists "$NAME" || { warn "Not installed."; return 1; }
  confirm "${C_R}Remove the MediaHelm Live container?${C_0} (config and backups are KEPT)" || { echo "Cancelled."; return 1; }
  d rm -f "$NAME" >/dev/null 2>&1; exists "$WATCHTOWER" && d rm -f "$WATCHTOWER" >/dev/null 2>&1
  ok "Removed. Reinstall any time with option 1 — your settings come back with it."
}

do_recreate() {  # fresh container from the image already on this machine
  exists "$NAME" || { warn "Not installed — use First-time setup."; return 1; }
  local src img; src="$(config_mount "$NAME")"; img="$(d inspect -f '{{.Image}}' "$NAME" 2>/dev/null)"
  [ -z "$src" ] && { err "Couldn't find the /config mount — aborting."; return 1; }
  d rm -f "$NAME" >/dev/null 2>&1
  run_container "$src" "${img:-$IMAGE}" || { err "Couldn't start the container."; return 1; }
  health_wait && ok "Recreated (same version, settings kept)." || warn "Started, but not answering yet — check Logs."
}

do_where() {
  local t; t="$(target)"
  echo "Container : ${t:-not installed}"
  echo "Image     : $IMAGE"
  echo "Config    : $( [ -n "$t" ] && config_mount "$t" || echo — )  (mounted at /config)"
  echo "Backups   : $BACKUP_DIR"
  echo "This menu : $SELF"
  echo "Change the backups folder with MHL_BACKUP_DIR=/path ./$(basename "$SELF")"
}

do_reset_password() {  # break-glass: remove the dashboard password
  local t; t="$(target)"; [ -z "$t" ] && { warn "Not installed."; return 1; }
  confirm "Remove the dashboard password so you can log in and set a new one?" || { echo "Cancelled."; return 1; }
  local src img; src="$(config_mount "$t")"; img="$(d inspect -f '{{.Image}}' "$t" 2>/dev/null)"
  [ -z "$src" ] && { err "Couldn't find the /config mount — aborting."; return 1; }
  d stop "$t" >/dev/null 2>&1           # the app rewrites its config, so edit it while stopped
  if d run --rm --entrypoint python -v "$src:/config" "$img" -c \
    "import json,os;p='/config/config.json';d=json.load(open(p));d['dashboard_password_hash']='';t=p+'.tmp';f=open(t,'w');json.dump(d,f,indent=2,sort_keys=True);f.close();os.replace(t,p)"; then
    ok "Dashboard password removed. Open http://$(first_ip):$PORT and set a new one under Settings → Security."
  else
    err "Couldn't edit the config — nothing changed."
  fi
  d start "$t" >/dev/null 2>&1
}

# ---- screen ------------------------------------------------------------------
banner() {
  cat <<EOF
${C_O} █   █ ████ ███  ███  ██  █  █ ████ █    █   █
 ██ ██ █    █  █  █  █  █ █  █ █    █    ██ ██
 █ █ █ ███  █  █  █  ████ ████ ███  █    █ █ █
 █   █ █    █  █  █  █  █ █  █ █    █    █   █
 █   █ ████ ███  ███ █  █ █  █ ████ ████ █   █${C_0}
${C_B} MediaHelm ${C_O}Live${C_0}${C_B} by Muneris — Operations${C_0}  ${C_D}menu v$MENU_VERSION${C_0}
EOF
}

info_block() {
  local t st i l upd mount auto
  t="$(target)"
  if [ -z "$t" ]; then st="${C_D}not installed${C_0}"
  elif running "$t"; then st="${C_G}● running${C_0} ($t)"
  else st="${C_R}● stopped${C_0} ($t)"; fi
  i="$(installed_version)"; l="$(latest_version)"
  if [ -n "$i" ] && [ -n "$l" ] && [ "$i" != "$l" ]; then upd="  ${C_Y}⬆ $l available${C_0}"
  elif [ -n "$i" ] && [ "$i" = "$l" ]; then upd="  ${C_G}✓ up to date${C_0}"; else upd=""; fi
  mount="$( [ -n "$t" ] && config_mount "$t" )"
  exists "$WATCHTOWER" && auto="${C_G}on${C_0} (daily)" || auto="off"
  echo " Server    : $(hostname 2>/dev/null) ($(server_ips))"
  echo " Version   : ${i:-—}$upd"
  echo " Container : $st"
  echo " Dashboard : http://$(first_ip):$PORT"
  echo " Config    : ${mount:-—}"
  echo " Backups   : $BACKUP_DIR"
  echo " Auto-upd. : $auto"
}

section() {  # fixed-width rule so every section lines up
  local rule="————————————————————————————————————————————————" n=$(( 44 - ${#1} ))
  printf "\n ${C_D}——${C_0} ${C_B}%s${C_0} ${C_D}%s${C_0}\n" "$1" "${rule:0:$n}"
}
item()    { printf "  %3s. %-24s${C_D}%s${C_0}\n" "$1" "$2" "${3:-}"; }

menu_screen() {
  clear 2>/dev/null || true
  banner; echo; info_block
  section "Setup & Updates"
  item 1  "First-time setup"        "(pull + start)"
  item 2  "Update"                  "(backup + pull + auto-rollback)"
  item 3  "Recreate only"           "(no pull, settings kept)"
  section "Container Control"
  item 4  "Start";  item 5 "Stop";  item 6 "Restart"
  item 7  "Status & health check"
  section "Logs"
  item 8  "Follow live logs";       item 9 "Last 200 lines"
  section "Utilities"
  item 10 "Migrate from Tunaar"     "(keeps settings & licence)"
  item 11 "Roll back"               "(to the previous version)"
  item 12 "Back up config now"
  item 13 "Restore a config backup"
  item 14 "Automatic daily updates" "(Watchtower on / off)"
  item 15 "Connection details"      "(Plex / Emby / Jellyfin)"
  item 16 "Prune unused images"
  item 17 "Where things are kept"   "(config, backups, image)"
  item 18 "Update this menu"        "(get the latest menu)"
  item 19 "Reset dash. password"    "(break-glass: removes it)"
  echo
  printf "  ${C_R}%3s. %-24s%s${C_0}\n" 99 "Uninstall" "(config & backups kept)"
  echo; echo "    0. Exit"; echo
}

menu() {
  # MHL_MENU_STDIN=1 lets the menu read choices from a pipe (used by the tests).
  [ -t 0 ] || [ "${MHL_MENU_STDIN:-0}" = "1" ] || { usage; return 2; }
  local c t
  while true; do
    menu_screen
    read -r -p "  Choose: " c || exit 0
    echo
    case "$c" in
      1) do_install;; 2) do_update;; 3) do_recreate;;
      4) do_start;; 5) do_stop;; 6) do_restart;; 7) do_status;;
      8) do_logs;; 9) do_logs200;;
      10) do_migrate;; 11) do_rollback;;
      12) t="$(target)"; [ -n "$t" ] && backup_config "$t" || warn "Not installed.";;
      13) do_restore;; 14) do_autoupdate;; 15) do_connect;; 16) do_prune;;
      17) do_where;; 18) do_self_update;; 19) do_reset_password;;
      99) do_uninstall;;
      0|q|Q) echo "Bye."; exit 0;;
      *) warn "Unknown choice.";;
    esac
    echo; read -r -p "  Press Enter to return to the menu..." _ || exit 0
  done
}

usage() {
  cat <<EOF
Usage: $(basename "$0") [command]

  (no command)   interactive menu
  update         back up, pull latest, health-check, roll back if it fails
  install        first-time setup
  recreate       fresh container, same version (no pull)
  migrate        move an existing Tunaar container to MediaHelm Live
  rollback       return to the version before the last update
  status         container, health and version
  version        installed vs latest version
  backup         back up config now
  restore FILE   restore config from a backup file
  logs           follow live logs
  self-update    download the latest version of this menu
  reset-password remove the dashboard password (if you've forgotten it)
  help           this text

Add -y (or MHL_ASSUME_YES=1) to answer yes to prompts, e.g. for cron.
EOF
}

# ---- entry -------------------------------------------------------------------
[ "${1:-}" = "-y" ] && { ASSUME_YES=1; shift; }
cmd="${1:-menu}"; shift || true
case "$cmd" in
  menu)        menu ;;
  update)      do_update ;;
  install)     do_install ;;
  recreate)    do_recreate ;;
  migrate)     do_migrate ;;
  rollback)    do_rollback ;;
  status)      do_status ;;
  version)     do_version ;;
  backup)      t="$(target)"; [ -n "$t" ] && backup_config "$t" || { warn "Not installed."; false; } ;;
  restore)     do_restore "${1:-}" ;;
  logs)        do_logs ;;
  self-update) do_self_update ;;
  reset-password) do_reset_password ;;
  help|-h|--help) usage ;;
  *)           usage; exit 2 ;;
esac
