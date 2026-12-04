#!/usr/bin/env bash
# Upload a finished Consortium Yocto build to S3, then exit, power off or
# terminate the EC2 instance.
#
#   ./post-build.sh [--action exit|poweroff|terminate] [--date DDMMYY] [--dry-run]
#
# Uploads, in order:
#   /workspace/sstate-cache  -> s3://consortium-build/sstate-cache/
#   /workspace/downloads     -> s3://consortium-build/downloads/
#   every deploy/images/<machine>/ under /workspace/*-yocto-bsp/build-*/{tmp,tmp-glibc}/
#                            -> s3://consortium-build/builds/<DDMMYY>/<machine>/
#
# Environment (flags win):
#   POST_BUILD_ACTION  exit (default) | poweroff | terminate
#   BUILD_DATE         DDMMYY folder name; default today in TZ (e.g. TZ=Asia/Hong_Kong)
#
# /workspace is instance-store NVMe and is wiped when the instance stops, so the
# instance is only powered off or terminated after every upload succeeded; any
# failure forces `exit`. Chain it with `;` rather than `&&` so a failed build
# still saves its sstate:
#   bitbake st-image-weston; ./post-build.sh --action poweroff
set -uo pipefail

WORKSPACE=/workspace
S3_BUCKET=s3://consortium-build
DL_DIR="$WORKSPACE/downloads"
SSTATE_DIR="$WORKSPACE/sstate-cache"

ACTION=${POST_BUILD_ACTION:-exit}
DATE=${BUILD_DATE:-$(date +%d%m%y)}
DRY_RUN=0

usage() { sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --action) ACTION=$2; shift 2 ;;
    --date) DATE=$2; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage 0 ;;
    *) echo "unknown argument: $1" >&2; usage 1 ;;
  esac
done

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarn:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

case "$ACTION" in exit|poweroff|terminate) ;; *) die "action must be exit, poweroff or terminate (got '$ACTION')" ;; esac
[[ $DATE =~ ^[0-9]{6}$ ]] || die "date must be DDMMYY (got '$DATE')"
command -v aws >/dev/null 2>&1 || die "aws CLI not found (setup.sh installs it)"

DRY=()
[[ $DRY_RUN -eq 1 ]] && DRY=(--dryrun)

# ---------------------------------------------------------------- notify ----
# Placeholder: web push to phone. Called with a title and a one-line body at
# the end of the run (and before the instance goes down). Wire up ntfy,
# Pushover or a Web Push endpoint here, e.g. from a POST_BUILD_NOTIFY_URL.
notify() { # <title> <body>
  log "notify: $1 — $2"
  # TODO: send "$1" / "$2" to the phone.
}

# ---------------------------------------------------------------- upload ----
FAILED=()

sync_to() { # <label> <src dir> <s3 dest> [aws s3 sync args...]
  local label=$1 src=$2 dest=$3; shift 3
  if [[ ! -d $src ]]; then warn "$label: $src not found; skipping"; return; fi
  log "Uploading $label: $src -> $dest"
  if ! aws s3 sync --only-show-errors "${DRY[@]}" "$src" "$dest" "$@"; then
    warn "$label: upload failed"
    FAILED+=("$label")
  fi
}

# The hash-equivalence database (BB_HASHSERVE_DB_DIR) is SQLite inside
# sstate-cache. While a bitbake server runs it is mid-transaction with -wal/-shm
# files beside it, which vanish mid-sync and are never valid to restore. The
# server outlives the `bitbake` client by a few seconds, so wait for it: on a
# clean exit SQLite checkpoints into hashserv.db and removes them.
wait_for_bitbake() {
  local i
  for ((i = 0; i < 60; i++)); do
    pgrep -u "$(id -u)" -f 'bitbake-server|bin/bitbake ' >/dev/null || return 0
    ((i == 0)) && log "Waiting for bitbake to exit before uploading sstate"
    sleep 2
  done
  return 1
}
if [[ $DRY_RUN -eq 0 ]] && ! wait_for_bitbake; then
  warn "sstate-cache: bitbake still running after 120 s; not uploading a live hash database"
  FAILED+=(sstate-cache)
else
  # Same exclusions as setup.sh's restore: lock files, scratch, SQLite journals.
  sync_to sstate-cache "$SSTATE_DIR/" "$S3_BUCKET/sstate-cache/" \
    --exclude '*.lock' --exclude 'tmp*' --exclude 'hashserv.db-*'
fi
sync_to downloads "$DL_DIR/" "$S3_BUCKET/downloads/" --exclude '*.lock' --exclude 'tmp*'

# Every machine with deploy images, in any build dir of either BSP. TMPDIR is
# `tmp` here, `tmp-glibc` where a distro sets TCLIBCAPPEND; take both.
declare -A SEEN=()
shopt -s nullglob
for images in "$WORKSPACE"/*-yocto-bsp/build-*/{tmp,tmp-glibc}/deploy/images/*/; do
  images=${images%/}
  machine=${images##*/}
  if [[ -n ${SEEN[$machine]:-} ]]; then
    warn "$machine: also built in ${SEEN[$machine]}; skipping $images (one upload per machine)"
    continue
  fi
  SEEN[$machine]=$images
  # Symlinks are followed (the default), so `Image` and the flash layouts'
  # names arrive as files beside their versioned targets, as in earlier builds.
  sync_to "images/$machine" "$images/" "$S3_BUCKET/builds/$DATE/$machine/"
done
shopt -u nullglob
[[ ${#SEEN[@]} -eq 0 ]] && warn "no deploy/images/<machine> directories found under $WORKSPACE"

# ---------------------------------------------------------------- finish ----
MACHINES=$(IFS=,; echo "${!SEEN[*]}")
if [[ ${#FAILED[@]} -gt 0 ]]; then
  notify "Consortium build: upload failed" "failed: ${FAILED[*]}; staying up"
  die "upload failed for: ${FAILED[*]}; not powering off (instance store would lose it)"
fi
notify "Consortium build uploaded" "builds/$DATE: ${MACHINES:-no images}; action: $ACTION"

imds() { # <path>
  local token
  token=$(curl -fsS -m 2 -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' \
    http://169.254.169.254/latest/api/token 2>/dev/null) || return 1
  curl -fsS -m 2 -H "X-aws-ec2-metadata-token: $token" "http://169.254.169.254/latest/meta-data/$1"
}

run() { if [[ $DRY_RUN -eq 1 ]]; then log "(dry run) $*"; else "$@"; fi; }

if [[ $ACTION == terminate ]]; then
  if id=$(imds instance-id) && region=$(imds placement/region); then
    # A permission check first, so a refusal falls back to poweroff instead of
    # leaving the instance running.
    probe=$(aws ec2 terminate-instances --dry-run --region "$region" --instance-ids "$id" 2>&1)
    if [[ $probe == *DryRunOperation* ]]; then
      log "Terminating $id ($region)"
      run aws ec2 terminate-instances --region "$region" --instance-ids "$id" --output text >/dev/null
      exit 0
    fi
    warn "not allowed to terminate $id (instance role lacks ec2:TerminateInstances); powering off instead"
  else
    warn "not on EC2 (no instance metadata); powering off instead"
  fi
  ACTION=poweroff
fi

case "$ACTION" in
  # Stops or terminates per the instance's shutdown behavior setting.
  poweroff) log "Powering off"; run sudo systemctl poweroff ;;
  exit) log "Done; leaving the instance running" ;;
esac
