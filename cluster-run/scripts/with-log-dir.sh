#!/usr/bin/env bash
set -euo pipefail

# Wrap a cluster-run step script when inputs.log_dir is set: redirect the
# script's stdout/stderr into <log_dir>/<job_name>/<logfile> so the workflow
# console only shows minimal phase status lines. State channels (GITHUB_ENV,
# GITHUB_OUTPUT, GITHUB_PATH, exit codes) are left untouched, and with an
# empty log_dir the target command execs transparently.

_reject() {
  echo "::error::$1"
  exit 1
}

if [ "$#" -lt 4 ] || [ "${3:-}" != "--" ]; then
  echo "::error::Usage: with-log-dir.sh <phase> <logfile> -- <cmd...>" >&2
  exit 2
fi
phase="$1"
logfile="$2"
shift 3

[[ "$phase" =~ ^[a-z0-9_-]+$ ]] || _reject "Invalid phase name"
[[ "$logfile" =~ ^[A-Za-z0-9._-]+$ ]] || _reject "Invalid log file name"

if [ -z "${INPUT_LOG_DIR:-}" ]; then
  exec "$@"
fi

# Validate the caller-provided directory before any output is redirected.
dir="${INPUT_LOG_DIR}"
case "$dir" in
  /*) ;;
  *) _reject "log_dir must be an absolute path" ;;
esac
case "$dir" in
  *[[:cntrl:]]*) _reject "log_dir must not contain control characters" ;;
esac
while [ "$dir" != "/" ] && [ "$dir" != "${dir%/}" ]; do
  dir="${dir%/}"
done
case "${dir}/" in
  /|*/./*|*/../*|*//*) _reject "log_dir must be a normalized absolute path without '.' or '..' segments" ;;
esac
if [ -n "${GITHUB_WORKSPACE:-}" ]; then
  _ws="$GITHUB_WORKSPACE"
  _phys_ws="$(cd -P -- "$GITHUB_WORKSPACE" 2>/dev/null && pwd -P || true)"
  for _w in "$_ws" "$_phys_ws"; do
    [ -n "$_w" ] || continue
    while [ "$_w" != "/" ] && [ "$_w" != "${_w%/}" ]; do
      _w="${_w%/}"
    done
    case "$dir" in
      "$_w"|"$_w"/*) _reject "log_dir must be outside GITHUB_WORKSPACE" ;;
    esac
  done
fi
_cur=""
IFS='/' read -ra _segs <<< "${dir#/}"
for _seg in "${_segs[@]}"; do
  [ -n "$_seg" ] || continue
  _cur="${_cur}/${_seg}"
  if [ -L "$_cur" ]; then
    _reject "log_dir must not be or traverse a symlink"
  fi
  if [ -e "$_cur" ] && [ ! -d "$_cur" ]; then
    _reject "log_dir path component is not a directory"
  fi
done

job_dir="${dir}/${JOB_NAME:-_setup}"
_orig_umask="$(umask)"
umask 077
mkdir -p -- "$job_dir" || _reject "Unable to create log_dir"
[ -d "$job_dir" ] && [ -w "$job_dir" ] || _reject "log_dir is not a writable directory"
log_path="${job_dir}/${logfile}"
if [ -L "$log_path" ] || { [ -e "$log_path" ] && [ ! -f "$log_path" ]; }; then
  _reject "Refusing to write log to non-regular path"
fi
exec 4>>"$log_path" || _reject "Unable to open log file"
chmod 0600 "$log_path" 2>/dev/null || true
# Restore the caller umask so NAS artifacts and dashboard records keep their
# standard permissions; only the log file itself stays private.
umask "$_orig_umask"

printf '[cluster-run] phase=%s status=started\n' "$phase"
set +e
"$@" >&4 2>&1
rc=$?
set -e
exec 4>&-

# The runner echoes resolved step env values into the console log, so redirecting
# stdout alone cannot hide internal handoffs. Mask them (log_dir mode only) once
# the producing step finishes; later step env echoes then render as ***.
_mask_internal_values() {
  local file="$1" key val
  [ -n "$file" ] && [ -f "$file" ] || return 0
  while IFS='=' read -r key val; do
    case "$key" in
      SOURCE_STAGE_DIR|master_runtime_dir|queue_reason|task_pods|pod_queue|unscheduled_pods)
        [ -n "$val" ] && printf '::add-mask::%s\n' "$val"
        ;;
    esac
  done < "$file"
}
_mask_internal_values "${GITHUB_ENV:-}"
_mask_internal_values "${GITHUB_OUTPUT:-}"

if [ "$rc" -eq 0 ]; then
  printf '[cluster-run] phase=%s status=completed\n' "$phase"
else
  printf '::error::[cluster-run] phase=%s status=failed rc=%s\n' "$phase" "$rc"
fi
exit "$rc"