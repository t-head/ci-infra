#!/usr/bin/env bash
set -euo pipefail

# Best-effort archival of this invocation's cluster-run private logs and
# invocation-stamped pod snapshots from INPUT_LOG_DIR into an exclusive folder:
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

  file_size() {
    if stat -c '%s' "$1" >/dev/null 2>&1; then
      stat -c '%s' "$1"
    else
      stat -f '%z' "$1"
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

  # Validate runner ephemeral directories up front (fail closed).
  [ -n "${RUNNER_TEMP:-}" ] && [ -d "$RUNNER_TEMP" ] || exit 1
  [ -n "${GITHUB_WORKSPACE:-}" ] && [ -d "$GITHUB_WORKSPACE" ] || exit 1
  temp_real="$(cd -P -- "$RUNNER_TEMP" && pwd -P)"
  ws_real="$(cd -P -- "$GITHUB_WORKSPACE" && pwd -P)"
  ws_lex="$GITHUB_WORKSPACE"
  while [ "$ws_lex" != "/" ] && [ "$ws_lex" != "${ws_lex%/}" ]; do
    ws_lex="${ws_lex%/}"
  done

  # Validate INPUT_LOG_DIR with the exact same admission policy as with-log-dir.sh,
  # including rejecting any path inside GITHUB_WORKSPACE (lexical or physical).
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
  for w in "$ws_lex" "$ws_real"; do
    [ -n "$w" ] || continue
    case "$log_dir" in
      "$w"|"$w"/*) exit 1 ;;
    esac
  done
  cur=""
  IFS='/' read -ra log_segs <<< "${log_dir#/}"
  for seg in "${log_segs[@]}"; do
    [ -n "$seg" ] || continue
    cur="${cur}/${seg}"
    [ ! -L "$cur" ] && [ -d "$cur" ] || exit 1
  done
  log_dir_real="$(cd -P -- "$log_dir" && pwd -P)"
  [ "$log_dir_real" != "/" ] || exit 1
  for w in "$ws_lex" "$ws_real"; do
    [ -n "$w" ] || continue
    case "$log_dir_real" in
      "$w"|"$w"/*) exit 1 ;;
    esac
  done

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

  archive_id="${CLUSTER_RUN_ARCHIVE_ID:-}"
  [[ -n "$archive_id" && "$archive_id" != "." && "$archive_id" != ".." && "$archive_id" =~ ^[A-Za-z0-9._-]+$ ]] || exit 1

  job_name="${JOB_NAME:-}"
  if [ -n "$job_name" ]; then
    [[ "$job_name" != "." && "$job_name" != ".." && "$job_name" =~ ^[A-Za-z0-9._-]+$ ]] || exit 1
  fi
  invocation_id="${CLUSTER_RUN_INVOCATION_ID:-}"
  if [ -n "$invocation_id" ]; then
    [[ "$invocation_id" != "." && "$invocation_id" != ".." && "$invocation_id" =~ ^[A-Za-z0-9._-]+$ ]] || exit 1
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

  check_no_overlap "$root_real" "$temp_real" || exit 1
  check_no_overlap "$root_real" "$ws_real" || exit 1
  check_no_overlap "$root_real" "$log_dir_real" || exit 1

  # Collect only log slices recorded by with-log-dir.sh for this invocation.
  # Indexed parallel arrays preserve Bash 3.2 compatibility.
  rec_keys=()
  rec_srcs=()
  rec_names=()
  rec_starts=()
  rec_ends=()

  record_slice() {
    local kind="$1" ph="$2" rel="$3" fname="$4" s_off="$5" e_off="$6"
    local expected_rel expected_fname src_dir src_path cur_sz idx found=-1
    case "$ph" in
      setup|stage|submit|monitor|cleanup|summary|dmesg) ;;
      *) return 1 ;;
    esac
    if [ "$ph" = "setup" ] || [ -z "$job_name" ]; then
      expected_rel="_setup"
    else
      expected_rel="$job_name"
    fi
    [ "$rel" = "$expected_rel" ] || return 1
    if [ "$ph" = "setup" ]; then
      expected_fname="setup-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}.log"
    else
      expected_fname="${ph}.log"
    fi
    [ "$fname" = "$expected_fname" ] || return 1
    [[ "$s_off" =~ ^[0-9]+$ ]] || return 1
    if [ "$kind" = "END" ]; then
      [[ "$e_off" =~ ^[0-9]+$ ]] || return 1
      [ "$e_off" -ge "$s_off" ] || return 1
    elif [ "$kind" = "START" ]; then
      [ -z "$e_off" ] || return 1
    else
      return 1
    fi

    src_dir="${log_dir}/${rel}"
    [ ! -L "$src_dir" ] && [ -d "$src_dir" ] || return 1
    src_path="${src_dir}/${fname}"
    [ ! -L "$src_path" ] && [ -f "$src_path" ] || return 1
    cur_sz="$(file_size "$src_path")" || return 1
    [[ "$cur_sz" =~ ^[0-9]+$ ]] || return 1
    [ "$s_off" -le "$cur_sz" ] || return 1
    if [ -n "$e_off" ] && [ "$e_off" -gt "$cur_sz" ]; then
      return 1
    fi

    local key="${ph}:${rel}:${fname}"
    for (( idx=0; idx<${#rec_keys[@]}; idx++ )); do
      if [ "${rec_keys[$idx]}" = "$key" ]; then
        found="$idx"
        break
      fi
    done
    if [ "$found" -ge 0 ]; then
      rec_starts[$found]="$s_off"
      rec_ends[$found]="$e_off"
    else
      rec_keys+=("$key")
      rec_srcs+=("$src_path")
      rec_names+=("$fname")
      rec_starts+=("$s_off")
      rec_ends+=("$e_off")
    fi
    return 0
  }

  manifest_dir="${log_dir}/.archive-manifests"
  if [ -L "$manifest_dir" ]; then
    exit 1
  fi
  if [ -e "$manifest_dir" ]; then
    check_dir "$manifest_dir" private
    manifest_path="${manifest_dir}/${archive_id}.tsv"
    if [ -L "$manifest_path" ]; then
      exit 1
    fi
    if [ -e "$manifest_path" ]; then
      [ -f "$manifest_path" ] && [ -O "$manifest_path" ] || exit 1
      while IFS=$'\t' read -r m_kind m_phase m_rel m_fname m_start m_end m_extra || [ -n "${m_kind:-}" ]; do
        [ -n "${m_kind:-}" ] || continue
        [ -z "${m_extra:-}" ] || exit 1
        record_slice "$m_kind" "${m_phase:-}" "${m_rel:-}" "${m_fname:-}" "${m_start:-}" "${m_end:-}"
      done < "$manifest_path"
    fi
  fi

  # Collect only invocation-stamped pod snapshot JSONs belonging to this invocation.
  snap_files=()
  if [ -n "$job_name" ] && [ -n "$invocation_id" ]; then
    src_job_dir="${log_dir}/${job_name}"
    if [ -L "$src_job_dir" ]; then
      exit 1
    fi
    if [ -d "$src_job_dir" ]; then
      stamp_file="${src_job_dir}/.pod-snapshot-stamp"
      if [ -L "$stamp_file" ]; then
        exit 1
      fi
      if [ -f "$stamp_file" ] && [ -O "$stamp_file" ]; then
        expected_stamp="${GITHUB_RUN_ID}:${GITHUB_RUN_ATTEMPT}:${invocation_id}"
        actual_stamp=""
        if ! IFS= read -r -d '' actual_stamp < "$stamp_file"; then
          if [ "$actual_stamp" = "$expected_stamp" ]; then
            for fixed_snap in pod-status.json pod-events.json; do
              cand="${src_job_dir}/${fixed_snap}"
              if [ -L "$cand" ]; then
                exit 1
              fi
              if [ -e "$cand" ]; then
                [ -f "$cand" ] || exit 1
                snap_files+=("$cand")
              fi
            done
            for cand in "${src_job_dir}"/pod-status-worker-*.json; do
              base="${cand##*/}"
              [[ "$base" =~ ^pod-status-worker-[0-9]+\.json$ ]] || continue
              if [ -L "$cand" ]; then
                exit 1
              fi
              [ -f "$cand" ] || exit 1
              snap_files+=("$cand")
            done
          fi
        fi
      fi
    fi
  fi

  if [ "${#rec_srcs[@]}" -eq 0 ] && [ "${#snap_files[@]}" -eq 0 ]; then
    printf '[cluster-run] phase=archive status=skipped\n' >&3
    exit 0
  fi

  if [ -n "$job_name" ]; then
    base_folder="$job_name"
  else
    safe_gh_job="$(printf '%s' "${GITHUB_JOB_NAME:-job}" | tr -c 'A-Za-z0-9._-' '-' | sed 's/^-*//; s/-*$//')"
    safe_gh_job="${safe_gh_job:0:64}"
    safe_gh_job="${safe_gh_job%-}"
    if [ -z "$safe_gh_job" ] || [ "$safe_gh_job" = "." ] || [ "$safe_gh_job" = ".." ]; then
      safe_gh_job="job"
    fi
    base_folder="_setup-${safe_gh_job}"
  fi

  inv_tag="${archive_id%%-*}"
  if [ -z "$inv_tag" ] || [[ ! "$inv_tag" =~ ^[A-Za-z0-9._-]+$ ]]; then
    inv_tag="${archive_id:0:12}"
  fi
  inv_tag="${inv_tag:0:16}"

  cur="$root_real"
  for seg in "${subpath_segs[@]}"; do
    cur="${cur}/${seg}"
    ensure_dir "$cur" shared
  done

  run_dir="${cur}/${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
  ensure_dir "$run_dir" private

  # Create a brand-new exclusive destination directory so repeated invocations
  # with the same job_name never mix or inherit stale archived files.
  dest_job_dir=""
  candidate_dir="${run_dir}/${base_folder}"
  if [ -n "$job_name" ] && mkdir -m 0700 -- "$candidate_dir" 2>/dev/null; then
    dest_job_dir="$candidate_dir"
  else
    if [ -n "$job_name" ]; then
      check_dir "$candidate_dir" private
    fi
    candidate_dir="${run_dir}/${base_folder}-${inv_tag}"
    if mkdir -m 0700 -- "$candidate_dir" 2>/dev/null; then
      dest_job_dir="$candidate_dir"
    else
      check_dir "$candidate_dir" private
      candidate_dir="${run_dir}/${base_folder}-${archive_id}"
      mkdir -m 0700 -- "$candidate_dir"
      dest_job_dir="$candidate_dir"
    fi
  fi
  check_dir "$dest_job_dir" private

  move_flags=(-f)
  case "${OSTYPE:-}" in
    linux*) move_flags+=(-T) ;;
    darwin*) move_flags+=(-h) ;;
  esac

  write_slice_to_stage() {
    local src="$1" stage="$2" start="$3" end="$4" cur_sz len
    cur_sz="$(file_size "$src")" || return 1
    [[ "$cur_sz" =~ ^[0-9]+$ ]] || return 1
    [ "$start" -le "$cur_sz" ] || return 1
    if [ -n "$end" ] && [ "$end" -gt "$cur_sz" ]; then
      return 1
    fi
    if [ "$start" -eq 0 ] && { [ -z "$end" ] || [ "$end" -eq "$cur_sz" ]; }; then
      cp "$src" "$stage"
      return $?
    fi
    if [ -n "$end" ] && [ "$end" -eq "$start" ]; then
      : > "$stage"
      return $?
    fi
    if command -v python3 >/dev/null 2>&1; then
      python3 -I -B -c '
import sys
src, dst, start, end = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
with open(src, "rb") as fin, open(dst, "wb") as fout:
    fin.seek(start)
    rem = None if end == "" else int(end) - start
    while rem is None or rem > 0:
        chunk = fin.read(65536 if rem is None else min(65536, rem))
        if not chunk:
            if rem is not None and rem > 0:
                sys.exit(1)
            break
        fout.write(chunk)
        if rem is not None:
            rem -= len(chunk)
' "$src" "$stage" "$start" "$end"
      return $?
    fi
    if [ -z "$end" ]; then
      tail -c +"$((start + 1))" "$src" > "$stage"
    else
      len=$((end - start))
      dd if="$src" of="$stage" bs=1 skip="$start" count="$len" 2>/dev/null
    fi
  }

  copy_private_entry() {
    local src="$1" base="$2" start="$3" end="$4" dst stage
    [[ "$base" != "." && "$base" != ".." && "$base" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
    dst="${dest_job_dir}/${base}"
    [ ! -L "$dst" ] && [ ! -e "$dst" ] || return 1
    stage="$(mktemp "${dest_job_dir}/.archive-tmp-XXXXXXXX")" || return 1
    if [ ! -L "$stage" ] && [ -f "$stage" ] &&
       write_slice_to_stage "$src" "$stage" "$start" "$end" &&
       chmod 0600 "$stage" &&
       [ ! -L "$dst" ] && [ ! -d "$dst" ] &&
       mv "${move_flags[@]}" -- "$stage" "$dst"; then
      return 0
    fi
    rm -f -- "$stage" 2>/dev/null || true
    return 1
  }

  for (( i=0; i<${#rec_srcs[@]}; i++ )); do
    copy_private_entry "${rec_srcs[$i]}" "${rec_names[$i]}" "${rec_starts[$i]}" "${rec_ends[$i]}"
  done
  for (( i=0; i<${#snap_files[@]}; i++ )); do
    copy_private_entry "${snap_files[$i]}" "${snap_files[$i]##*/}" 0 ""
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
