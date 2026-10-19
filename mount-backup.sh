#!/bin/bash
SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
export PATH=$PATH:$SCRIPT_DIR:/snap/bin
# shellcheck source=backup-common.sh
source "$SCRIPT_DIR/backup-common.sh"
# shellcheck source=backup-restic.sh
source "$SCRIPT_DIR/backup-restic.sh"
resolve_backends

ui_tool=
target_mount=
keep_mount=
bind_mounted=
fuse_mounted=
direct_mounted=
mount_pid=
fuse_dir=
mount_log=
mount_error=
load_error=
borg_major=
borg_list_prog=
backup_ids=()
backup_names=()
backup_labels=()

die() {
  echo "$1" >&2
  if [ -n "$ui_tool" ]; then
    ui_message "Fehler" "$1" || true
  fi
  exit 1
}

backend_label() {
  case "$1" in
    borg) printf 'Borg' ;;
    restic) printf 'Restic' ;;
    rustic) printf 'Rustic' ;;
    *) printf '%s' "$1" ;;
  esac
}

ui_init() {
  if [ ! -r /dev/tty ] || [ ! -w /dev/tty ]; then
    echo "mount-backup.sh braucht ein Terminal" >&2
    exit 1
  fi
  if command -v whiptail >/dev/null 2>&1; then
    ui_tool=whiptail
  elif command -v dialog >/dev/null 2>&1; then
    ui_tool=dialog
  else
    ui_tool=plain
  fi
}

ui_size() {
  local count=$1
  ui_menu_height=$count
  if [ "$ui_menu_height" -gt 16 ]; then
    ui_menu_height=16
  fi
  if [ "$ui_menu_height" -lt 1 ]; then
    ui_menu_height=1
  fi
  ui_height=$((ui_menu_height + 8))
}

ui_input() {
  local title=$1 prompt=$2 default=$3 result rc
  if [ "$ui_tool" = "plain" ]; then
    printf '%s\n%s [%s]: ' "$title" "$prompt" "$default" >/dev/tty
    if ! read -r result </dev/tty; then
      return 1
    fi
    if [ -z "$result" ]; then
      result=$default
    fi
    printf '%s' "$result"
    return 0
  fi
  result=$("$ui_tool" --title "$title" --inputbox "$prompt" 10 76 "$default" 2>&1 >/dev/tty) || return $?
  result=${result//$'\r'/}
  result=${result//$'\n'/}
  printf '%s' "$result"
}

ui_menu() {
  local title=$1 prompt=$2
  shift 2
  local -a tags=() labels=() args=() notags=(--notags)
  local result rc i n
  while [ $# -ge 2 ]; do
    tags+=("$1")
    labels+=("$2")
    shift 2
  done
  n=${#tags[@]}
  if [ "$n" -eq 0 ]; then
    return 1
  fi
  if [ "$ui_tool" = "plain" ]; then
    {
      printf '%s\n%s\n\n' "$title" "$prompt"
      for i in "${!tags[@]}"; do
        printf '%2d) %s\n' "$((i + 1))" "${labels[$i]}"
      done
      printf 'Auswahl: '
    } >/dev/tty
    if ! read -r result </dev/tty; then
      return 1
    fi
    if ! [[ "$result" =~ ^[0-9]+$ ]] || [ "$result" -lt 1 ] || [ "$result" -gt "$n" ]; then
      echo "Ungültige Auswahl" >&2
      return 1
    fi
    printf '%s' "${tags[$((result - 1))]}"
    return 0
  fi
  ui_size "$n"
  if [ "$ui_tool" = "dialog" ]; then
    notags=(--no-tags)
  fi
  for i in "${!tags[@]}"; do
    args+=("${tags[$i]}" "${labels[$i]}")
  done
  result=$("$ui_tool" "${notags[@]}" --title "$title" --menu "$prompt" "$ui_height" 76 "$ui_menu_height" "${args[@]}" 2>&1 >/dev/tty) || return $?
  result=${result//$'\r'/}
  result=${result//$'\n'/}
  printf '%s' "$result"
}

ui_message() {
  local title=$1 text=$2
  if [ "$ui_tool" = "plain" ]; then
    printf '%s\n%s\n' "$title" "$text" >/dev/tty
    return 0
  fi
  "$ui_tool" --title "$title" --msgbox "$text" 16 76 >/dev/tty
}

ui_yesno() {
  local title=$1 text=$2 answer
  if [ "$ui_tool" = "plain" ]; then
    printf '%s\n%s\n[j/N]: ' "$title" "$text" >/dev/tty
    if ! read -r answer </dev/tty; then
      return 1
    fi
    case "$answer" in
      j|J|y|Y) return 0 ;;
      *) return 1 ;;
    esac
  fi
  "$ui_tool" --title "$title" --yesno "$text" 12 76 >/dev/tty
}

ui_info() {
  local title=$1 text=$2
  if [ "$ui_tool" = "plain" ]; then
    printf '%s\n%s\n' "$title" "$text" >/dev/tty
    return 0
  fi
  "$ui_tool" --title "$title" --infobox "$text" 8 76 >/dev/tty
}

choose_mountpoint() {
  local preset=${1:-${BACKUP_MOUNTPOINT:-/mnt}} entered
  while true; do
    entered=$(ui_input "Einhängepunkt" "Wohin soll das Backup eingehängt werden?" "$preset") || exit 0
    if [ "$entered" != "/" ]; then
      entered=${entered%/}
    fi
    preset=$entered
    case "$entered" in
      ''|*$'\n'*|*$'\r'*)
        ui_message "Einhängepunkt" "Der Pfad ist ungültig."
        continue
        ;;
      /*) ;;
      *)
        ui_message "Einhängepunkt" "Der Pfad muss mit / beginnen."
        continue
        ;;
    esac
    if [ "$entered" = "/" ]; then
      ui_message "Einhängepunkt" "Der Pfad / ist nicht erlaubt."
      continue
    fi
    if [ ! -e "$entered" ]; then
      ui_yesno "Einhängepunkt" "Das Verzeichnis existiert nicht. Anlegen?" || continue
      if ! mkdir -p -- "$entered"; then
        ui_message "Einhängepunkt" "Das Verzeichnis konnte nicht angelegt werden."
        continue
      fi
    fi
    if [ -L "$entered" ] || [ ! -d "$entered" ]; then
      ui_message "Einhängepunkt" "Der Pfad ist kein Verzeichnis."
      continue
    fi
    if [ ! -r "$entered" ] || [ ! -x "$entered" ]; then
      ui_message "Einhängepunkt" "Das Verzeichnis ist nicht zugreifbar."
      continue
    fi
    if mountpoint -q "$entered"; then
      ui_message "Einhängepunkt" "Dort ist bereits etwas eingehängt."
      continue
    fi
    if find "$entered" -mindepth 1 -maxdepth 1 -print -quit | grep -q .; then
      ui_yesno "Einhängepunkt" "Das Verzeichnis ist nicht leer. Der Inhalt wird verdeckt, solange das Backup eingehängt ist. Fortfahren?" || continue
    fi
    target_mount=$entered
    return 0
  done
}

choose_backend() {
  local choice
  if [ "$BACKUP_BORG" != "y" ] || [ "$BACKUP_RESTIC" != "y" ]; then
    return 0
  fi
  choice=$(ui_menu "Backend" "Backend wählen" borg Borg "$RESTIC_PROGRAM" "$(backend_label "$RESTIC_PROGRAM")") || exit 0
  if [ "$choice" = "borg" ]; then
    BACKUP_RESTIC=
  else
    BACKUP_BORG=
  fi
  export BACKUP_BORG BACKUP_RESTIC
}

check_selected_backend() {
  if [ "$BACKUP_BORG" = "y" ]; then
    if [ -z "$BORG_PASSPHRASE" ]; then
      die "Kein Borg-Passwort angegeben"
    fi
    if [ -z "$BORG_REPO" ]; then
      die "Kein Borg-Repository angegeben"
    fi
    if ! command -v borg >/dev/null 2>&1; then
      die "borg ist nicht installiert"
    fi
    export BORG_PASSPHRASE BORG_REPO
    return 0
  fi
  fallback_from_rustic
  if [ -n "$rustic_fallback_warning" ]; then
    ui_message "Hinweis" "$rustic_fallback_warning"
  fi
  if [ -n "$restic_program_error" ]; then
    die "$restic_program_error"
  fi
  if [ -z "$RESTIC_PASSWORD" ]; then
    die "Kein Passwort für $RESTIC_PROGRAM angegeben"
  fi
  if [ -z "$RESTIC_REPOSITORY" ]; then
    die "Kein Repository für $RESTIC_PROGRAM angegeben"
  fi
  if ! command -v "$RESTIC_PROGRAM" >/dev/null 2>&1; then
    die "$RESTIC_PROGRAM ist nicht installiert"
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    die "python3 wird für die Schnappschussliste benötigt"
  fi
  export RESTIC_PASSWORD RESTIC_REPOSITORY
}

prepare_restic_env() {
  if [ "$RESTIC_PROGRAM" != "rustic" ]; then
    return 0
  fi
  if [ -n "$rustic_rest_repository" ]; then
    export RUSTIC_REPOSITORY="$rustic_rest_repository"
  else
    export RUSTIC_REPOSITORY="$RESTIC_REPOSITORY"
  fi
  export RUSTIC_PASSWORD="$RESTIC_PASSWORD"
}

snapshot_rows() {
  python3 -c '
import json, re, sys
data = json.load(sys.stdin)

def emit(node):
    if isinstance(node, dict):
        sid = node.get("id")
        when = node.get("time")
        if isinstance(sid, str) and len(sid) >= 8 and when is not None:
            print_row(node)
            return
        for value in node.values():
            emit(value)
    elif isinstance(node, list):
        for value in node:
            emit(value)

def print_row(node):
    when = str(node.get("time") or "")
    when = when.replace("T", " ", 1)
    when = when.split(".", 1)[0]
    when = when.replace("Z", "")
    when = re.sub(r"[+-][0-9]{2}:[0-9]{2}$", "", when)
    when = when.replace("\t", " ").replace("\n", " ").replace("\r", " ")
    host = str(node.get("hostname") or "")
    label = str(node.get("label") or "")
    tags = node.get("tags") or []
    if isinstance(tags, str):
        tags = [tags]
    tag_text = ",".join(str(tag) for tag in tags)
    parts = [part.replace("\t", " ").replace("\n", " ").replace("\r", " ") for part in (when, host, label, tag_text)]
    text = "  ".join(part for part in parts if part)
    sys.stdout.write(node["id"] + "\t" + when + "\t" + text + "\t\n")

emit(data)
'
}

sort_rows() {
  local raw=$1 first
  first=$(printf '%s\n' "$raw" | sed -n '1p' | cut -f2)
  if printf '%s' "$first" | grep -q '^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'; then
    printf '%s\n' "$raw" | sed '/^$/d' | LC_ALL=C sort -t "$(printf '\t')" -k2,2r
  else
    printf '%s\n' "$raw" | sed '/^$/d' | tac
  fi
}

fill_backups() {
  local line id when label name
  backup_ids=()
  backup_names=()
  backup_labels=()
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    [ -n "$line" ] || continue
    IFS=$'\t' read -r id when label name <<<"$line"
    [ -n "$id" ] || continue
    if [ -z "$label" ]; then
      label=$id
    fi
    backup_ids+=("$id")
    backup_names+=("$name")
    backup_labels+=("$label")
  done <<<"$1"
}

detect_borg() {
  local help
  help=$(borg --help 2>&1) || {
    load_error="borg --help ist fehlgeschlagen"
    return 1
  }
  if printf '%s\n' "$help" | grep -q rcreate; then
    borg_major=2
    if borg help rlist >/dev/null 2>&1; then
      borg_list_prog=rlist
    elif borg help repo-list >/dev/null 2>&1; then
      borg_list_prog=repo-list
    else
      load_error="borg rlist wird von dieser Borg-Version nicht angeboten"
      return 1
    fi
  else
    borg_major=1
    borg_list_prog=list
  fi
  borg_mount_help=$(borg mount --help 2>&1) || {
    load_error="borg mount --help ist fehlgeschlagen"
    return 1
  }
}

borg_list_cmd() {
  local format=$1
  if [ "$borg_major" = 2 ]; then
    if [ "$borg_list_prog" = rlist ]; then
      borg rlist --format "$format"
    else
      borg repo-list --format "$format"
    fi
  else
    borg list --format "$format" "$BORG_REPO"
  fi
}

time_looks_usable() {
  local when=$1
  printf '%s' "$when" | grep -q '^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
}

load_borg_backups() {
  local format err out rc when raw="" line id name label sorted
  detect_borg || return 1
  format=$'{id}\t{archive}\t{time:%Y-%m-%d %H:%M:%S}\n'
  err=$(mktemp) || {
    load_error="Temporäre Datei konnte nicht angelegt werden"
    return 1
  }
  out=$(borg_list_cmd "$format" 2>"$err")
  rc=$?
  when=$(printf '%s\n' "$out" | sed -n '1p' | cut -f3)
  if [ "$rc" -ne 0 ] || { [ -n "$out" ] && ! time_looks_usable "$when"; }; then
    if [ "$rc" -ne 0 ] && ! grep -qi -e format -e placeholder -e 'unbekann' "$err"; then
      load_error="Backups konnten nicht gelesen werden"
      if [ -s "$err" ]; then
        load_error+=$'\n\n'"$(tail -n 12 "$err" | cut -c 1-72)"
      fi
      rm -f "$err"
      return 1
    fi
    format=$'{id}\t{archive}\t{time}\n'
    out=$(borg_list_cmd "$format" 2>"$err")
    rc=$?
    if [ "$rc" -ne 0 ]; then
      load_error="Backups konnten nicht gelesen werden"
      if [ -s "$err" ]; then
        load_error+=$'\n\n'"$(tail -n 12 "$err" | cut -c 1-72)"
      fi
      rm -f "$err"
      return 1
    fi
  fi
  rm -f "$err"
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    [ -n "$line" ] || continue
    IFS=$'\t' read -r id name when <<<"$line"
    [ -n "$id" ] && [ -n "$name" ] || continue
    label="$when  $name"
    raw+="$id"$'\t'"$when"$'\t'"$label"$'\t'"$name"$'\n'
  done <<<"$out"
  if [ -z "$raw" ]; then
    fill_backups ""
    return 0
  fi
  sorted=$(sort_rows "$raw") || {
    load_error="Backups konnten nicht sortiert werden"
    return 1
  }
  fill_backups "$sorted"
}

load_restic_backups() {
  local err json rc raw sorted
  prepare_restic_env
  err=$(mktemp) || {
    load_error="Temporäre Datei konnte nicht angelegt werden"
    return 1
  }
  json=$(run_restic snapshots --json 2>"$err")
  rc=$?
  if [ "$rc" -ne 0 ]; then
    load_error="Backups konnten nicht gelesen werden"
    if [ -s "$err" ]; then
      load_error+=$'\n\n'"$(tail -n 12 "$err" | cut -c 1-72)"
    fi
    rm -f "$err"
    return 1
  fi
  rm -f "$err"
  if [ -z "$json" ]; then
    fill_backups ""
    return 0
  fi
  err=$(mktemp) || {
    load_error="Temporäre Datei konnte nicht angelegt werden"
    return 1
  }
  raw=$(printf '%s' "$json" | snapshot_rows 2>"$err")
  rc=$?
  if [ "$rc" -ne 0 ]; then
    load_error="Backups konnten nicht gelesen werden"
    if [ -s "$err" ]; then
      load_error+=$'\n\n'"$(tail -n 12 "$err" | cut -c 1-72)"
    fi
    rm -f "$err"
    return 1
  fi
  rm -f "$err"
  if [ -z "$raw" ]; then
    fill_backups ""
    return 0
  fi
  sorted=$(sort_rows "$raw") || {
    load_error="Backups konnten nicht sortiert werden"
    return 1
  }
  fill_backups "$sorted"
}

load_backups() {
  if [ "$BACKUP_BORG" = "y" ]; then
    load_borg_backups
    return $?
  fi
  load_restic_backups
}

log_excerpt() {
  if [ -s "$mount_log" ]; then
    printf '\n\n%s' "$(tail -n 12 "$mount_log" | cut -c 1-72)"
  fi
}

release_mount() {
  local path=$1
  if ! mountpoint -q "$path"; then
    return 0
  fi
  if umount "$path"; then
    return 0
  fi
  if command -v fusermount >/dev/null 2>&1 && fusermount -u "$path"; then
    return 0
  fi
  return 1
}

wait_mount() {
  local path=$1 i
  for i in $(seq 1 600); do
    if mountpoint -q "$path"; then
      return 0
    fi
    if [ -n "$mount_pid" ] && ! kill -0 "$mount_pid" 2>/dev/null; then
      mountpoint -q "$path"
      return $?
    fi
    sleep 0.1
  done
  mountpoint -q "$path"
}

wait_dir() {
  local path=$1 i
  for i in $(seq 1 300); do
    if [ -d "$path" ]; then
      return 0
    fi
    if [ -n "$mount_pid" ] && ! kill -0 "$mount_pid" 2>/dev/null; then
      [ -d "$path" ]
      return $?
    fi
    sleep 0.1
  done
  [ -d "$path" ]
}

harden_mount() {
  local path=$1 kind=$2
  if [ "$kind" = "bind" ]; then
    mount -o remount,bind,ro,nosymfollow "$path" 2>/dev/null || true
  else
    mount -o remount,ro,nosymfollow "$path" 2>/dev/null || true
  fi
}

launch() {
  mount_log=$(mktemp "${TMPDIR:-/tmp}/backup-mount.XXXXXX") || {
    mount_error="Temporäre Datei konnte nicht angelegt werden"
    return 1
  }
  start_detached "$mount_log" "$@"
  mount_pid=$start_detached_pid
}

borg_match_pattern() {
  local id=$1 name=$2 help
  help=$(borg help match-archives 2>&1 || true)
  if printf '%s\n' "$help" | grep -q 'aid:'; then
    printf 'aid:%s' "$id"
    return 0
  fi
  printf 'id:%s' "$name"
}

single_child() {
  local dir=$1 child count
  child=
  count=0
  single_child_path=
  while IFS= read -r -d '' child; do
    count=$((count + 1))
    single_child_path=$child
  done < <(find "$dir" -mindepth 1 -maxdepth 1 -print0)
  if [ "$count" -ne 1 ]; then
    return 1
  fi
  [ -d "$single_child_path" ]
}

wait_single_child() {
  local dir=$1 i
  for i in $(seq 1 50); do
    if single_child "$dir"; then
      return 0
    fi
    if [ -n "$mount_pid" ] && ! kill -0 "$mount_pid" 2>/dev/null; then
      single_child "$dir"
      return $?
    fi
    sleep 0.1
  done
  single_child "$dir"
}

note_mount_failure() {
  if [ -n "$fuse_dir" ] && mountpoint -q "$fuse_dir"; then
    fuse_mounted=1
  fi
  if [ -n "$target_mount" ] && mountpoint -q "$target_mount" && [ "$bind_mounted" != 1 ]; then
    direct_mounted=1
  fi
}

mount_borg() {
  local index=$1 id name pattern
  local -a match_args=()
  id=${backup_ids[$index]}
  name=${backup_names[$index]}
  if printf '%s\n' "$borg_mount_help" | grep -q REPOSITORY_OR_ARCHIVE; then
    launch borg mount -f "$BORG_REPO::$name" "$target_mount" || return 1
    if ! wait_mount "$target_mount"; then
      note_mount_failure
      mount_error="Das Backup konnte nicht eingehängt werden.$(log_excerpt)"
      return 1
    fi
    direct_mounted=1
    harden_mount "$target_mount" direct
    return 0
  fi
  fuse_dir=$(mktemp -d "${TMPDIR:-/tmp}/backup-mount.XXXXXX") || {
    mount_error="Temporäres Verzeichnis konnte nicht angelegt werden"
    return 1
  }
  pattern=$(borg_match_pattern "$id" "$name")
  if printf '%s\n' "$borg_mount_help" | grep -q -- '--match-archives'; then
    match_args=(-a "$pattern")
  elif printf '%s\n' "$borg_mount_help" | grep -q -- '--glob-archives'; then
    match_args=(--glob-archives "$name")
  else
    mount_error="Diese Borg-Version kann kein einzelnes Archiv einhängen"
    return 1
  fi
  launch borg mount -f "${match_args[@]}" "$fuse_dir" || return 1
  if ! wait_mount "$fuse_dir"; then
    note_mount_failure
    mount_error="Das Backup konnte nicht eingehängt werden.$(log_excerpt)"
    return 1
  fi
  fuse_mounted=1
  if ! wait_single_child "$fuse_dir"; then
    mount_error="Das Archiv liegt nicht als einzelnes Verzeichnis im Einhängepunkt.$(log_excerpt)"
    return 1
  fi
  if ! mount --bind "$single_child_path" "$target_mount"; then
    mount_error="Das Backup konnte nicht nach $target_mount eingehängt werden."
    return 1
  fi
  bind_mounted=1
  harden_mount "$target_mount" bind
}

mount_restic_repo() {
  local dest=$1
  if [ "$RESTIC_PROGRAM" = "rustic" ]; then
    prepare_restic_env
    if [ -n "$2" ]; then
      launch rustic mount "$dest" "$2" || return 1
    else
      launch rustic mount "$dest" || return 1
    fi
  else
    launch restic "${restic_ssh_opts[@]}" mount "$dest" || return 1
  fi
  wait_mount "$dest"
}

mount_restic() {
  local index=$1 id snap
  id=${backup_ids[$index]}
  if [ "$RESTIC_PROGRAM" = "rustic" ]; then
    if ! mount_restic_repo "$target_mount" "$id"; then
      note_mount_failure
      mount_error="Das Backup konnte nicht eingehängt werden.$(log_excerpt)"
      return 1
    fi
    direct_mounted=1
    harden_mount "$target_mount" direct
    return 0
  fi
  fuse_dir=$(mktemp -d "${TMPDIR:-/tmp}/backup-mount.XXXXXX") || {
    mount_error="Temporäres Verzeichnis konnte nicht angelegt werden"
    return 1
  }
  if ! mount_restic_repo "$fuse_dir"; then
    note_mount_failure
    mount_error="Das Backup konnte nicht eingehängt werden.$(log_excerpt)"
    return 1
  fi
  fuse_mounted=1
  snap="$fuse_dir/ids/$id"
  if ! wait_dir "$snap"; then
    snap=$(find "$fuse_dir/ids" -mindepth 1 -maxdepth 1 -type d -name "${id:0:8}*" -print -quit 2>/dev/null || true)
  fi
  if [ -z "$snap" ] || [ ! -d "$snap" ]; then
    mount_error="Der Schnappschuss ist im Einhängepunkt nicht sichtbar.$(log_excerpt)"
    return 1
  fi
  if ! mount --bind "$snap" "$target_mount"; then
    mount_error="Das Backup konnte nicht nach $target_mount eingehängt werden."
    return 1
  fi
  bind_mounted=1
  harden_mount "$target_mount" bind
}

mount_selected() {
  local index=$1
  if [ -z "${backup_labels[$index]+x}" ]; then
    mount_error="Unbekannte Auswahl"
    return 1
  fi
  if ! command -v mount >/dev/null 2>&1 || ! command -v mountpoint >/dev/null 2>&1; then
    mount_error="mount und mountpoint werden benötigt"
    return 1
  fi
  if [ "$BACKUP_BORG" = "y" ]; then
    mount_borg "$index"
    return $?
  fi
  mount_restic "$index"
}

unmount_now() {
  local i
  if [ "$bind_mounted" = 1 ]; then
    release_mount "$target_mount" || return 1
    bind_mounted=
  fi
  if [ "$direct_mounted" = 1 ]; then
    release_mount "$target_mount" || return 1
    direct_mounted=
  fi
  if [ "$fuse_mounted" = 1 ]; then
    release_mount "$fuse_dir" || return 1
    fuse_mounted=
  fi
  if [ -n "$mount_pid" ]; then
    for i in $(seq 1 50); do
      kill -0 "$mount_pid" 2>/dev/null || break
      sleep 0.1
    done
    if kill -0 "$mount_pid" 2>/dev/null; then
      kill -INT "$mount_pid" 2>/dev/null || true
      sleep 0.2
    fi
    if ! kill -0 "$mount_pid" 2>/dev/null; then
      mount_pid=
    fi
  fi
  if [ -n "$fuse_dir" ]; then
    rmdir "$fuse_dir" 2>/dev/null || true
    if [ ! -d "$fuse_dir" ]; then
      fuse_dir=
    fi
  fi
  if [ -n "$mount_log" ] && [ ! -d "/proc/${mount_pid:-0}" ]; then
    rm -f "$mount_log"
    mount_log=
  fi
}

cleanup() {
  if [ "$keep_mount" = 1 ]; then
    return 0
  fi
  unmount_now || true
  remove_ssh_wrapper
}

main() {
  local preset choice
  if [ $# -gt 1 ]; then
    echo "mount-backup.sh erwartet höchstens den Einhängepunkt" >&2
    exit 1
  fi
  ui_init
  if [ -z "$BACKUP_BORG" ] && [ -z "$BACKUP_RESTIC" ]; then
    die "Kein Backup-Backend ausgewählt"
  fi
  if ! command -v mountpoint >/dev/null 2>&1; then
    die "mountpoint ist nicht installiert"
  fi
  preset=${1:-${BACKUP_MOUNTPOINT:-/mnt}}
  choose_mountpoint "$preset"
  choose_backend
  check_selected_backend
  if ! apply_ssh_key; then
    die "$ssh_key_error"
  fi
  trap cleanup EXIT
  trap 'exit 1' INT TERM
  ui_info "Backups" "Backups werden gelesen …"
  if ! load_backups; then
    die "$load_error"
  fi
  if [ "${#backup_labels[@]}" -eq 0 ]; then
    die "Keine Backups vorhanden"
  fi
  choice=$(menu_backups) || exit 0
  ui_info "Backup" "Backup wird eingehängt …"
  if ! mount_selected "$choice"; then
    unmount_now || true
    die "$mount_error"
  fi
  while true; do
    ui_message "Backup eingehängt" "Das Backup ist unter $target_mount eingehängt.

Die Dateien sind in einem anderen Terminal lesbar.
OK hängt das Backup aus."
    if unmount_now; then
      break
    fi
    if ui_yesno "Aushängen" "Aushängen ist fehlgeschlagen. Erneut versuchen?"; then
      continue
    fi
    keep_mount=1
    echo "Das Backup bleibt unter $target_mount eingehängt." >&2
    exit 0
  done
}

menu_backups() {
  local -a args=()
  local i
  for i in "${!backup_labels[@]}"; do
    args+=("$i" "${backup_labels[$i]}")
  done
  ui_menu "Backup" "Backup wählen" "${args[@]}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
