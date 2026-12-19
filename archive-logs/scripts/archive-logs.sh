#!/usr/bin/env bash
# Archive a runner-local log directory into persistent private storage.
# Best-effort by contract: this script always exits 0, and every failure mode
# emits a path-free warning instead of changing the job result.
set -uo pipefail
LC_ALL=C

warn() { printf '::warning::archive-logs: %s\n' "$1"; }

check_path() {
  # Reject symlinked components and non-directory components on an absolute path.
  local p="$1" cur="" seg
  local -a segs=()
  IFS='/' read -ra segs <<< "${p#/}"
  for seg in "${segs[@]}"; do
    [ -n "$seg" ] || continue
    cur="$cur/$seg"
    [ ! -L "$cur" ] || return 1
    if [ -e "$cur" ] && [ ! -d "$cur" ]; then return 1; fi
  done
  return 0
}

main() (
  set -euo pipefail
  umask 077
  local root="${PPU_CI_PRIVATE_RESULTS_ROOT:-}" log_dir="${INPUT_LOG_DIR:-}" subpath="${INPUT_SUBPATH:-}"
  local run_dir ws dest dest_root

  [ -n "$root" ] || { warn "PPU_CI_PRIVATE_RESULTS_ROOT is unset; nothing archived"; exit 0; }
  [ -d "$log_dir" ] || { warn "log_dir is absent; nothing to archive"; exit 0; }
  case "$root" in /*) ;; *) warn "results root must be an absolute path"; exit 0 ;; esac
  case "$root" in *[[:cntrl:]]*) warn "results root contains control characters"; exit 0 ;; esac
  while [ "$root" != "/" ] && [ "$root" != "${root%/}" ]; do root=${root%/}; done
  case "$root" in /) warn "results root must not be /"; exit 0 ;; esac
  case "$log_dir" in /*) ;; *) warn "log_dir must be an absolute path"; exit 0 ;; esac
  case "$log_dir" in *[[:cntrl:]]*) warn "log_dir contains control characters"; exit 0 ;; esac
  while [ "$log_dir" != "/" ] && [ "$log_dir" != "${log_dir%/}" ]; do log_dir=${log_dir%/}; done
  case "$log_dir" in /) warn "log_dir must not be /"; exit 0 ;; esac
  # Normalized absolute paths only: no dot segments and no duplicate separators.
  case "$root/" in *//*|*/./*|*/../*) warn "results root must be normalized"; exit 0 ;; esac
  case "$log_dir/" in *//*|*/./*|*/../*) warn "log_dir must be normalized"; exit 0 ;; esac
  case "$subpath" in ''|/*|*'//'*) warn "subpath must be a relative path"; exit 0 ;; esac
  case "$subpath" in *[[:cntrl:]]*) warn "subpath contains control characters"; exit 0 ;; esac
  case "/$subpath/" in */../*|*/./*) warn "subpath must not contain . or .. segments"; exit 0 ;; esac
  subpath=${subpath%/}

  # macOS exposes /var and /tmp as symlinks into /private; compare physical paths.
  case "$OSTYPE" in
    darwin*)
      case "$log_dir" in /tmp|/tmp/*|/var|/var/*) log_dir="/private$log_dir" ;; esac
      case "$root" in /tmp|/tmp/*|/var|/var/*) root="/private$root" ;; esac
      ;;
  esac

  dest_root="$root/$subpath"
  if [ -n "${GITHUB_WORKSPACE:-}" ]; then
    ws="$(cd -P -- "$GITHUB_WORKSPACE" && pwd -P)"
    case "$log_dir" in "$ws"|"$ws"/*) warn "log_dir must be outside GITHUB_WORKSPACE"; exit 0 ;; esac
    case "$dest_root" in "$ws"|"$ws"/*) warn "destination must be outside GITHUB_WORKSPACE"; exit 0 ;; esac
  fi
  check_path "$log_dir" || { warn "log_dir has a symlinked or non-directory component"; exit 0; }

  run_dir="${GITHUB_RUN_ID:-manual}-${GITHUB_RUN_ATTEMPT:-1}"
  # Parallel jobs and matrix legs share run id and attempt, so each producer gets
  # its own directory; top-ups inside one job reuse it because the runner name
  # is stable for the whole job.
  dest="$dest_root/$run_dir/${RUNNER_NAME:-${GITHUB_JOB:-manual}}"
  check_path "$dest" || { warn "destination has a symlinked or non-directory component"; exit 0; }

  mkdir -p -- "$dest"
  chmod 0700 "$dest"
  cp -R -P -- "$log_dir/." "$dest/"
  # Never archive symlinks: they would point outside private storage.
  find "$dest" -type l -delete
  find "$dest" -type d -exec chmod 0700 {} +
  find "$dest" -type f -exec chmod 0600 {} +
  printf 'archive-logs: archived %s file(s)\n' "$(find "$dest" -type f | wc -l | tr -d ' ')"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf 'destination=%s\n' "$dest" >> "$GITHUB_OUTPUT"
  fi
)

if [ -n "${PPU_CI_PRIVATE_RESULTS_ROOT:-}" ]; then
  _mask="${PPU_CI_PRIVATE_RESULTS_ROOT//%/%25}"
  _mask="${_mask//$'\r'/%0D}"
  _mask="${_mask//$'\n'/%0A}"
  printf '::add-mask::%s\n' "$_mask"
fi
# Suppress main's stderr (I/O diagnostics contain local paths) and keep the
# path-free failure warning. main runs as a plain command so errexit applies.
main 2>/dev/null
rc=$?
if [ "$rc" -ne 0 ]; then
  warn "archival failed; the job result is unchanged"
fi
exit 0
