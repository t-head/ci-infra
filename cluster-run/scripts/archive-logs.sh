#!/usr/bin/env bash
set -euo pipefail

# Best-effort archival of cluster-run private logs and pod snapshots from
# INPUT_LOG_DIR into:
#   $PPU_CI_PRIVATE_RESULTS_ROOT/<INPUT_ARCHIVE_LOGS_SUBPATH>/<GITHUB_RUN_ID>-<GITHUB_RUN_ATTEMPT>/<job_folder>/
# Opt-in: no-op when INPUT_LOG_DIR, INPUT_ARCHIVE_LOGS_SUBPATH, or
# PPU_CI_PRIVATE_RESULTS_ROOT is empty. Never fails the job or prints paths.

LC_ALL=C

if [ -z "${INPUT_LOG_DIR:-}" ] || [ -z "${INPUT_ARCHIVE_LOGS_SUBPATH:-}" ] || [ -z "${PPU_CI_PRIVATE_RESULTS_ROOT:-}" ]; then
  exit 0
fi

_raw_root="$PPU_CI_PRIVATE_RESULTS_ROOT"
_norm_root="$_raw_root"
while [ "$_norm_root" != "/" ] && [ "$_norm_root" != "${_norm_root%/}" ]; do
  _norm_root="${_norm_root%/}"
done
case "$_raw_root" in
  /*)
    case "$_raw_root" in
      *[[:cntrl:]]*) ;;
      *)
        if [ "$_norm_root" != "/" ]; then
          _mask_root="${_raw_root//%/%25}"
          printf '::add-mask::%s\n' "$_mask_root"
          if [ "$_norm_root" != "$_raw_root" ]; then
            _mask_norm="${_norm_root//%/%25}"
            printf '::add-mask::%s\n' "$_mask_norm"
          fi
        fi
        ;;
    esac
    ;;
esac

exec 3>&1
archive_rc=0
set +e
(
  set -euo pipefail
  umask 077
  shopt -s nullglob

  dir_mode() {
    if stat -c '%a' "$1" >/dev/null 2>&1; then
      stat -c '%a' "$1"
    else
      stat -f '%Lp' "$1"
    fi
  }

  check_dir() {
    local path="$1" scope="$2" mode
    [ ! -L "$path" ] && [ -d "$path" ] || return 1
    mode="$(dir_mode "$path")" || return 1
    if [ "$scope" = "private" ]; then
      [ -O "$path" ] || return 1
      case "$mode" in
        700|2700) ;;
        *) return 1 ;;
      esac
    else
      case "$mode" in
        700|750|755|2700|2750|2755) ;;
        *) return 1 ;;
      esac
    fi
  }

  ensure_dir() {
    local path="$1" scope="$2"
    [ ! -L "$path" ] || return 1
    if [ ! -e "$path" ]; then
      mkdir -m 0700 -- "$path" 2>/dev/null || true
    fi
    check_dir "$path" "$scope"
  }

  check_no_overlap() {
    local a="$1" b="$2"
    [ "$a" != "/" ] && [ "$b" != "/" ] || return 1
    case "$a" in
      "$b"|"$b"/*) return 1 ;;
    esac
    case "$b" in
      "$a"/*) return 1 ;;
    esac
  }

  log_dir="$INPUT_LOG_DIR"
  case "$log_dir" in
    /*) ;;
    *) exit 1 ;;
  esac
  case "$log_dir" in
    *[[:cntrl:]]*) exit 1 ;;
  esac
  while [ "$log_dir" != "/" ] && [ "$log_dir" != "${log_dir%/}" ]; do
    log_dir="${log_dir%/}"
  done
  case "${log_dir}/" in
    /|*/./*|*/../*|*//*) exit 1 ;;
  esac
  cur=""
  IFS='/' read -ra log_segs <<< "${log_dir#/}"
  for seg in "${log_segs[@]}"; do
    [ -n "$seg" ] || continue
    cur="${cur}/${seg}"
    [ ! -L "$cur" ] && [ -d "$cur" ] || exit 1
  done
  log_dir_real="$(cd -P -- "$log_dir" && pwd -P)"
  [ "$log_dir_real" != "/" ] || exit 1

  subpath="$INPUT_ARCHIVE_LOGS_SUBPATH"
  case "$subpath" in
    ''|/*|*/|*//*|*[[:cntrl:]]*) exit 1 ;;
  esac
  IFS='/' read -ra subpath_segs <<< "$subpath"
  [ "${#subpath_segs[@]}" -ge 1 ] && [ "${#subpath_segs[@]}" -le 6 ] || exit 1
  for seg in "${subpath_segs[@]}"; do
    [[ "$seg" != "." && "$seg" != ".." && "$seg" =~ ^[A-Za-z0-9._-]+$ ]] || exit 1
  done

  [[ "${GITHUB_RUN_ID:-}" =~ ^[0-9]+$ ]] || exit 1
  [[ "${GITHUB_RUN_ATTEMPT:-}" =~ ^[0-9]+$ ]] || exit 1
  job_name="${JOB_NAME:-}"
  if [ -n "$job_name" ]; then
    [[ "$job_name" != "." && "$job_name" != ".." && "$job_name" =~ ^[A-Za-z0-9._-]+$ ]] || exit 1
  fi

  root="$PPU_CI_PRIVATE_RESULTS_ROOT"
  case "$root" in
    /*) ;;
    *) exit 1 ;;
  esac
  case "$root" in
    *[[:cntrl:]]*) exit 1 ;;
  esac
  while [ "$root" != "/" ] && [ "$root" != "${root%/}" ]; do
    root="${root%/}"
  done
  case "${root}/" in
    /|*/./*|*/../*|*//*) exit 1 ;;
  esac
  check_dir "$root" shared
  root_real="$(cd -P -- "$root" && pwd -P)"
  [ "$root_real" != "/" ] || exit 1
  check_dir "$root_real" shared

  [ -n "${RUNNER_TEMP:-}" ] && [ -d "$RUNNER_TEMP" ] || exit 1
  [ -n "${GITHUB_WORKSPACE:-}" ] && [ -d "$GITHUB_WORKSPACE" ] || exit 1
  for ephemeral in "$RUNNER_TEMP" "$GITHUB_WORKSPACE"; do
    eph_real="$(cd -P -- "$ephemeral" && pwd -P)"
    check_no_overlap "$root_real" "$eph_real" || exit 1
  done
  check_no_overlap "$root_real" "$log_dir_real" || exit 1

  files=()
  collect_regular_file() {
    local path="$1"
    if [ -L "$path" ]; then
      return 1
    fi
    if [ -e "$path" ]; then
      [ -f "$path" ] || return 1
      files+=("$path")
    fi
    return 0
  }

  setup_dir="${log_dir}/_setup"
  setup_log="${setup_dir}/setup-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}.log"
  if [ -L "$setup_dir" ]; then
    exit 1
  fi
  if [ -e "$setup_dir" ]; then
    [ -d "$setup_dir" ] || exit 1
    collect_regular_file "$setup_log"
    if [ -z "$job_name" ]; then
      for early_log in cleanup.log summary.log dmesg.log; do
        collect_regular_file "${setup_dir}/${early_log}"
      done
    fi
  fi

  if [ -n "$job_name" ]; then
    src_job_dir="${log_dir}/${job_name}"
    if [ -L "$src_job_dir" ]; then
      exit 1
    fi
    if [ -e "$src_job_dir" ]; then
      [ -d "$src_job_dir" ] || exit 1
      for candidate in "${src_job_dir}"/*.log "${src_job_dir}"/*.json; do
        collect_regular_file "$candidate"
      done
    fi
  fi

  if [ "${#files[@]}" -eq 0 ]; then
    printf '[cluster-run] phase=archive status=skipped\n' >&3
    exit 0
  fi

  if [ -n "$job_name" ]; then
    job_folder="$job_name"
  else
    safe_gh_job="$(printf '%s' "${GITHUB_JOB_NAME:-job}" | tr -c 'A-Za-z0-9._-' '-' | sed 's/^-*//; s/-*$//')"
    safe_gh_job="${safe_gh_job:0:64}"
    safe_gh_job="${safe_gh_job%-}"
    if [ -z "$safe_gh_job" ] || [ "$safe_gh_job" = "." ] || [ "$safe_gh_job" = ".." ]; then
      safe_gh_job="job"
    fi
    uid=""
    if [ -r /proc/sys/kernel/random/uuid ]; then
      uid="$(cut -d- -f1 /proc/sys/kernel/random/uuid 2>/dev/null || true)"
    fi
    if [[ ! "$uid" =~ ^[A-Za-z0-9]+$ ]]; then
      uid="$(date +%s)-$$-${RANDOM:-0}"
    fi
    job_folder="_setup-${safe_gh_job}-${uid}"
  fi

  cur="$root_real"
  for seg in "${subpath_segs[@]}"; do
    cur="${cur}/${seg}"
    ensure_dir "$cur" shared
  done

  cur="${cur}/${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
  ensure_dir "$cur" private

  dest_job_dir="${cur}/${job_folder}"
  ensure_dir "$dest_job_dir" private

  move_flags=(-f)
  case "${OSTYPE:-}" in
    linux*) move_flags+=(-T) ;;
    darwin*) move_flags+=(-h) ;;
  esac

  copy_private_file() {
    local src="$1" dst_dir="$2" base dst stage
    base="${src##*/}"
    [[ "$base" != "." && "$base" != ".." && "$base" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
    dst="${dst_dir}/${base}"
    [ ! -L "$dst" ] && { [ ! -e "$dst" ] || [ -f "$dst" ]; } || return 1
    stage="$(mktemp "${dst_dir}/.archive-tmp-XXXXXXXX")" || return 1
    if [ ! -L "$stage" ] && [ -f "$stage" ] &&
       cp "$src" "$stage" &&
       chmod 0600 "$stage" &&
       [ ! -L "$dst" ] && [ ! -d "$dst" ] &&
       mv "${move_flags[@]}" -- "$stage" "$dst"; then
      return 0
    fi
    rm -f -- "$stage" 2>/dev/null || true
    return 1
  }

  for f in "${files[@]}"; do
    copy_private_file "$f" "$dest_job_dir"
  done
  printf '[cluster-run] phase=archive status=completed\n' >&3
) >/dev/null 2>&1
archive_rc=$?
set -e
exec 3>&-

if [ "$archive_rc" -ne 0 ]; then
  printf '::warning::[cluster-run] private log archival skipped or failed\n'
fi
exit 0
