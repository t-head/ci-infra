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
  local run_dir ws dest

  [ -n "$root" ] || { warn "PPU_CI_PRIVATE_RESULTS_ROOT is unset; nothing archived"; exit 0; }
  [ -d "$log_dir" ] || { warn "log_dir is absent; nothing to archive"; exit 0; }
  case "$root" in /*) ;; *) warn "results root must be an absolute path"; exit 0 ;; esac
  case "$root" in *[[:cntrl:]]*) warn "results root contains control characters"; exit 0 ;; esac
  while [ "$root" != "/" ] && [ "$root" != "${root%/}" ]; do root=${root%/}; done
  [ "$root" != "/" ] || { warn "results root must not be /"; exit 0; }
  case "$log_dir" in /*) ;; *) warn "log_dir must be an absolute path"; exit 0 ;; esac
  case "$log_dir" in *[[:cntrl:]]*) warn "log_dir contains control characters"; exit 0 ;; esac
  while [ "$log_dir" != "/" ] && [ "$log_dir" != "${log_dir%/}" ]; do log_dir=${log_dir%/}; done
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

  if [ -n "${GITHUB_WORKSPACE:-}" ]; then
    ws="$(cd -P -- "$GITHUB_WORKSPACE" && pwd -P)"
    case "$log_dir" in "$ws"|"$ws"/*) warn "log_dir must be outside GITHUB_WORKSPACE"; exit 0 ;; esac
    case "$root" in "$ws"|"$ws"/*) warn "results root must be outside GITHUB_WORKSPACE"; exit 0 ;; esac
  fi
  check_path "$log_dir" || { warn "log_dir has a symlinked or non-directory component"; exit 0; }
  check_path "$root" || { warn "results root has a symlinked or non-directory component"; exit 0; }

  run_dir="${GITHUB_RUN_ID:-manual}-${GITHUB_RUN_ATTEMPT:-1}"
  dest="$root/$subpath/$run_dir"
  mkdir -p -- "$dest"
  chmod 0700 "$dest"
  cp -R -P -- "$log_dir/." "$dest/"
  find "$dest" -type d -exec chmod 0700 {} +
  find "$dest" -type f -exec chmod 0600 {} +
  printf 'archive-logs: archived %s file(s)\n' "$(find "$dest" -type f | wc -l | tr -d ' ')"
)

if [ -n "${PPU_CI_PRIVATE_RESULTS_ROOT:-}" ]; then
  _mask="${PPU_CI_PRIVATE_RESULTS_ROOT//%/%25}"
  printf '::add-mask::%s\n' "$_mask"
fi
# Call main as a plain command: inside an `if ! main` condition bash ignores
# errexit, so a mid-loop failure would not abort the copy.
main
rc=$?
if [ "$rc" -ne 0 ]; then
  warn "archival failed; the job result is unchanged"
fi
exit 0
