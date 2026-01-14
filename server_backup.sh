#!/bin/bash

# ==============================================================================
# SCRIPT: server_backup.sh
# AUTHOR: [Scott Courson]
# DESCRIPTION:  Robust system backup utility featuring:
#               - Multi-core compression (pigz) with fallback
#               - Incremental vs Full toggle (tar snapshots)
#               - Live progress calculation (time estimation based on history)
#               - Offsite cloud synchronization (rclone)
#               - Detailed logging and configuration reporting
# ==============================================================================

# --- Configuration (Defaults) ---
# Users should override these using flags, or modify defaults here.
SOURCE_DIR="/"
MOUNT_POINT="/mnt/backup_drive"          # GENERICIZED for GitHub
BACKUP_DIR="BootDriveBackups"
SNAPSHOT_FILE=""                         # Auto-generated if empty
CHECKPOINT_VAL=75000                     # Update frequency for UI
COMP_LEVEL="-1"                          # Default compression speed
FREE_CORES=1                             # Leave 1 core free for system tasks
USE_OFFSITE="false"
REMOTE_NAME="onedrive"                   # If I ever get fiber, this will be useful
REMOTE_PATH="backups/linux_server/"
UPLOAD_SPEED="0"                         # 0 = Unlimited

DATE=$(date +%Y-%m-%d_%H%M%S)
RETENTION_DAYS=14

# Exclude patterns (passed directly to tar)
EXCLUDE_FLAGS=(
    --exclude="$BACKUP_DIR"
    --exclude=/proc
    --exclude=/tmp
    --exclude=/mnt
    --exclude=/dev
    --exclude=/sys
    --exclude=/run
    --exclude=/media
    --exclude=/lost+found
    --exclude=/var/cache
    --exclude=/var/tmp
    --exclude=/swapfile
    --exclude=/music
    --exclude=/swap.img
    --exclude=/var/log
)

# --- Usage Description Function ---
usage() {
    echo "Usage: sudo $0 [options] [full]"
    echo ""
    echo "Options:"
    echo "  -S str    Source directory (default: /)"
    echo "  -M str    Mount point to verify (default: /mnt/backup_drive)"
    echo "  -D str    Destination directory (default: [Mount]/BootDriveBackups)"
    echo "  -N str    Snapshot metadata file path (default: [Dest]/backup.snar)"
    echo "  -c #      Checkpoint blocks (default: 75000)"
    echo "  -l str    Compression level/flags (default: -1)"
    echo "            Acceptable: -1 to -9, --fast, --best, --rsyncable"
    echo "  -f #      CPU cores to leave idle (default: 1)"
    echo "  -v        Verbose: List individual files (Disables Checkpoints)"
    echo "  -t        Test Mode: Show configuration and exit without backing up"
    echo "  -h, --help Display this help menu"
    echo ""
    echo "Arguments:"
    echo "  full      Perform a full backup (resets incremental chain)"
    exit 1
}

# Catch help flag anywhere in the command line
[[ " $@ " =~ " -h " || " $@ " =~ " --help " ]] && usage

# --- Flag Parsing ---
VERBOSE_MODE="false"
TEST_MODE="false"

while getopts "S:M:D:N:c:l:f:vth" opt; do
  case $opt in
    S) SOURCE_DIR="${OPTARG%/}"; [ -z "$SOURCE_DIR" ] && SOURCE_DIR="/" ;;
    M) MOUNT_POINT="${OPTARG%/}" ;;
    D) BACKUP_DIR="${OPTARG%/}" ;;
    N) SNAPSHOT_FILE="$OPTARG" ;;
    c) CHECKPOINT_VAL="$OPTARG" ;;
    l) COMP_LEVEL="$OPTARG" ;;
    f) FREE_CORES="$OPTARG" ;;
    v) VERBOSE_MODE="true" ;;
    t) TEST_MODE="true" ;;
    h|\?) usage ;;
  esac
done
shift $((OPTIND-1))

# --- Path Construction & Sanitization ---
BACKUP_DIR="${BACKUP_DIR#/}"
BACKUP_DIR="${MOUNT_POINT}/${BACKUP_DIR}"
[ -z "$SNAPSHOT_FILE" ] && SNAPSHOT_FILE="$BACKUP_DIR/backup.snar"

# Collapse multiple slashes
SOURCE_DIR=$(echo "$SOURCE_DIR" | tr -s '/')
MOUNT_POINT=$(echo "$MOUNT_POINT" | tr -s '/')
BACKUP_DIR=$(echo "$BACKUP_DIR" | tr -s '/')
SNAPSHOT_FILE=$(echo "$SNAPSHOT_FILE" | tr -s '/')

# Ensure paths start with / and have no trailing / (unless it is just /)
SOURCE_DIR="/${SOURCE_DIR#/}"
[[ "$SOURCE_DIR" != "/" ]] && SOURCE_DIR="${SOURCE_DIR%/}"

MOUNT_POINT="/${MOUNT_POINT#/}"
MOUNT_POINT="${MOUNT_POINT%/}"

BACKUP_DIR="/${BACKUP_DIR#/}"
BACKUP_DIR="${BACKUP_DIR%/}"

SNAPSHOT_FILE="/${SNAPSHOT_FILE#/}"
SNAPSHOT_FILE="${SNAPSHOT_FILE%/}"

# --- Root Check ---
if [[ $EUID -ne 0 ]]; then
   echo "ERROR: This script must be run as root (use sudo)."
   exit 1
fi

# --- Mount Integrity Check ---
if ! mountpoint -q "$MOUNT_POINT"; then
    echo "ERROR: $MOUNT_POINT is not mounted. Aborting."
    exit 1
fi

# Verify BACKUP_DIR is physically located on MOUNT_POINT
if [[ "$BACKUP_DIR" != "$MOUNT_POINT"* ]]; then
    echo "ERROR: Destination ($BACKUP_DIR) is not on the expected mount ($MOUNT_POINT)."
    echo "Check your -M and -D flags for consistency."
    exit 1
fi

# Verify SNAPSHOT_FILE is physically located on MOUNT_POINT
if [[ "$SNAPSHOT_FILE" != "$MOUNT_POINT"* ]]; then
    echo "ERROR: Snapshot file ($SNAPSHOT_FILE) is not on the expected mount ($MOUNT_POINT)."
    echo "Metadata must reside on the backup drive for portability."
    exit 1
fi

mkdir -p "$BACKUP_DIR"

# Set Backup Type
[ "$1" == "full" ] && TYPE="full" || TYPE="incr"

# Set Log file name
LOG_FILE="$BACKUP_DIR/backup_${TYPE}_${DATE}.log"

# Export variables for the 'tar exec' subshell
export START_TIME_SEC=$(date +%s)
export TARGET_DURATION=0
BACKUP_SUCCESS="false"
LOG_LIST=$(ls -t "$BACKUP_DIR"/backup_${TYPE}_*.log 2>/dev/null)

# --- Progress Estimation Logic ---
# Scans previous successful logs to calculate an estimated completion time
for p_log in $LOG_LIST; do
    if grep -q "SUCCESSFULLY COMPLETED" "$p_log"; then
        STATS=($(grep -i "Execution Time" "$p_log" | grep -oE '[0-9]+'))
        PREV_M=${STATS[0]:-0}
        PREV_S=${STATS[1]:-0}
        export TARGET_DURATION=$(( (PREV_M * 60) + PREV_S ))
        echo "[!] Found valid $TYPE baseline: ${PREV_M}m ${PREV_S}s (from $(basename "$p_log"))"
        break # Stop looking once we find the most recent successful one
    fi
done
[ "$TARGET_DURATION" -eq 0 ] && echo "[!] No previous successful $TYPE log found for baseline."

# --- Set interrupt detection ---
trap print_final_summary EXIT
trap 'exit 1' SIGINT SIGTERM

# Handle Snapshot for Full vs Incr
[ "$TYPE" == "full" ] && [ -f "$SNAPSHOT_FILE" ] && rm "$SNAPSHOT_FILE"

# Calculate available cores. Total minus Free, but not less than 1
TOTAL_CORES=$(nproc)
USE_CORES=$(( TOTAL_CORES - FREE_CORES ))
[ "$USE_CORES" -lt 1 ] && USE_CORES=1

# --- Compressor Setup ---
if command -v pigz >/dev/null 2>&1; then
    COMPRESSOR="pigz -p $USE_CORES $COMP_LEVEL"
    echo "[!] Multi-core detected ($TOTAL_CORES cores). Using $USE_CORES cores (Leaving $FREE_CORES free)."
else
    COMPRESSOR="gzip $COMP_LEVEL"
    echo "[!] pigz not found: Using single-core gzip."
fi

# --- Helper: Print Configuration Block ---
print_config_vars() {
    echo "--- Filesystem Configuration ---"
    echo "Source:          $SOURCE_DIR"
    echo "Mount Point:     $MOUNT_POINT"
    echo "Destination:     $BACKUP_DIR"
    echo "Snapshot File:   $SNAPSHOT_FILE"
    echo "Log File:        $LOG_FILE"
    echo
    echo "--- Backup Settings ---"
    echo "Type:            $TYPE"
    echo "Retention Days:  $RETENTION_DAYS"
    echo "Checkpoints:     $CHECKPOINT_VAL blocks"
    echo
    echo "--- Performance ---"
    echo "Total Cores:     $TOTAL_CORES"
    echo "Free Requested:  $FREE_CORES"
    echo "Cores Used:      $USE_CORES"
    echo "Compressor:      $COMPRESSOR"
    echo
    echo "--- Offsite / Cloud ---"
    echo "Enabled:         $USE_OFFSITE"
    if [ "$USE_OFFSITE" == "true" ]; then
        echo "Remote Name:     $REMOTE_NAME"
        echo "Remote Path:     $REMOTE_PATH"
        echo "Upload Speed:    $UPLOAD_SPEED"
    fi
    echo
    echo "--- Active Exclusions ---"
    for flag in "${EXCLUDE_FLAGS[@]}"; do
        echo "    ${flag#--exclude=}"
    done
}

# --- Summary Function ---
# Triggered by trap on EXIT
print_final_summary() {
    if [ "$TEST_MODE" != "true" ]; then
        if [ "$BACKUP_SUCCESS" != "true" ]; then
            echo -e "\n[!] Cleanup: Ensuring worker processes are stopped..."
            [ -n "$TAR_PID" ] && kill $TAR_PID 2>/dev/null
            STATUS="INTERRUPTED / FAILED"
        else
            STATUS="SUCCESSFULLY COMPLETED"
        fi

        END_TIME_SEC=$(date +%s)
        DURATION=$((END_TIME_SEC - START_TIME_SEC))

        [ -f "$BACKUP_DIR/backup_${TYPE}_${DATE}.tar.gz" ] && \
            FILE_SIZE=$(du -h "$BACKUP_DIR/backup_${TYPE}_${DATE}.tar.gz" | cut -f1) || FILE_SIZE="N/A"

        {
            echo -e "\n==================================="
            echo "BACKUP STATUS:  $STATUS"
            echo "Finished at:    $(date +'%Y-%m-%d %H:%M:%S')"
            echo "Execution Time: $((DURATION / 60))m $((DURATION % 60))s"
            echo "Archive Size:   $FILE_SIZE"
            echo "==================================="
            echo "VARIABLES USED:"
            print_config_vars
            echo "==================================="
        } | tee -a "$LOG_FILE"
    fi
}

# --- Test Mode Output ---
if [ "$TEST_MODE" == "true" ]; then
    echo "=== BACKUP TEST PROFILE (DRY RUN) ==="
    print_config_vars
    echo "====================================="
    exit 0
fi

# --- UI Configuration ---
UI_ARGS=()
FILTER_CMD="cat" # Default to doing nothing

if [ "$VERBOSE_MODE" == "true" ]; then
    UI_ARGS+=("-v")
else
    # Build the complex 'exec' command string for readability
    # NOTE: Variables escaped with \$ are evaluated at execution time by tar's subshell
    EXEC_CMD="NOW=\$(date +%s); "
    EXEC_CMD+="DIFF=\$((NOW - START_TIME_SEC)); "
    EXEC_CMD+="TS=\"[\$(date +%T) | +\$((DIFF / 60))m:\$((DIFF % 60))s]\"; "
    EXEC_CMD+="if [ \"\$TARGET_DURATION\" -gt 0 ]; then "
    EXEC_CMD+="  PCT=\$(( (DIFF * 100) / TARGET_DURATION )); "
    EXEC_CMD+="  [ \$PCT -gt 99 ] && PCT=99; "
    EXEC_CMD+="  printf \"\$TS (~\$PCT%%) \"; "
    EXEC_CMD+="else "
    EXEC_CMD+="  printf \"\$TS \"; "
    EXEC_CMD+="fi"

    UI_ARGS+=("--checkpoint=$CHECKPOINT_VAL")
    UI_ARGS+=("--checkpoint-action=exec=$EXEC_CMD")
    UI_ARGS+=("--checkpoint-action=echo=Working... ( %u units processed )")
fi

# --- Output Redirection ---
# Check if stdout (file descriptor 1) is a terminal
if [[ -t 1 ]]; then
    # Running in a terminal: Output to screen and log
    PIPE_CMD="tee -a \"$LOG_FILE\""
else
    # Running in cron: Output only to log and redirect stdout to null
    PIPE_CMD="cat >> \"$LOG_FILE\" 2>&1"
fi

# --- Main Execution ---
echo "Backup started at: $(date +"%Y-%m-%d %H:%M:%S")" | tee -a "$LOG_FILE"

# Run tar in background with compression and snapshotting
# nice: low CPU priority | ionice: low I/O priority
nice -n 19 ionice -c 3 \
tar --use-compress-program="$COMPRESSOR" -g "$SNAPSHOT_FILE" \
    -cpf "$BACKUP_DIR/backup_${TYPE}_${DATE}.tar.gz" \
    "${UI_ARGS[@]}" \
    "${EXCLUDE_FLAGS[@]}" --one-file-system "$SOURCE_DIR" "/boot" 2>&1 \
    | grep --line-buffered -v '/$' | eval "$PIPE_CMD" &

TAR_PID=$!
wait $TAR_PID
[ $? -eq 0 ] && BACKUP_SUCCESS="true"

# Cleanup old backups only on success
if [ "$BACKUP_SUCCESS" == "true" ]; then
    find "$BACKUP_DIR" -type f -mtime +$RETENTION_DAYS \( -name "backup_*.tar.gz" -o -name "backup_*.log" \) -delete

    # --- Offsite Sync (OneDrive/Cloud) ---
    if [ "$USE_OFFSITE" == "true" ]; then
        echo "[!] Starting offsite sync to $REMOTE_NAME:$REMOTE_PATH..." | tee -a "$LOG_FILE"

        # rclone sync mirrors the local BACKUP_DIR to the cloud path
        rclone sync "$BACKUP_DIR" "$REMOTE_NAME:$REMOTE_PATH" \
            --bwlimit "$UPLOAD_SPEED" \
            --transfers 1 \
            --progress \
            --log-file="$LOG_FILE" \
            --log-level INFO

        if [ $? -eq 0 ]; then
            echo "[!] Cloud sync completed successfully." | tee -a "$LOG_FILE"
        else
            echo "[!] ERROR: Cloud sync failed. Check $LOG_FILE for details." | tee -a "$LOG_FILE"
        fi
    fi
fi
