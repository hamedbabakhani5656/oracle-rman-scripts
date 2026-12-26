#!/bin/bash
# ==============================================================================
# Script Name : auto_restore.sh
# Description : Zero-Touch End-to-End Oracle RMAN Restore & Recovery
#               - Supports Level 0 ONLY or Level 0 + Multiple Level 1 Backups
#               - Multi-Channel Parallel RMAN Restore & Recovery
#               - Preserves True OMF Multiplexing across Data (/u02) & FRA (/u03)
#               - Collision-free Deterministic Naming for Non-OMF Mode
#               - Smart ORA-00093 Checker & Auto-Fixer (processes vs PGA limit)
# ==============================================================================

set -eo pipefail

# ۱. توابع کمکی برای تمیزکاری ورودی‌ها و محاسبات حافظه
clean_input() {
    echo "$1" | tr -d '\r\n\t ' | sed 's/[^[:print:]]//g'
}

format_mem() {
    local val=$(clean_input "$1")
    if [[ "$val" =~ ^[0-9]+$ ]]; then
        echo "${val}G"
    else
        echo "${val^^}"
    fi
}

to_mb() {
    local val=$(format_mem "$1")
    if [[ "$val" =~ ^([0-9]+)G$ ]]; then
        echo $(( ${BASH_REMATCH[1]} * 1024 ))
    elif [[ "$val" =~ ^([0-9]+)M$ ]]; then
        echo "${BASH_REMATCH[1]}"
    else
        echo "0"
    fi
}

# ۲. تابع هوشمند تحلیل خطا (Error Checker)
check_and_explain_error() {
    local phase="$1"
    local logfile="$2"
    echo ""
    echo "=================================================================="
    echo " ❌ [ERROR CHECKER] Script stopped at: $phase"
    echo "=================================================================="

    if grep -q "ORA-00093" "$logfile"; then
        local err_msg=$(grep "ORA-00093" "$logfile" | head -n 1)
        echo " -> REASON : $err_msg"
        echo " -> CAUSE  : 'pga_aggregate_limit' is smaller than (processes * 3MB) or (2 * pga_target)."
        echo " -> ACTION : Increase pga_aggregate_limit OR reduce 'processes'."
    elif grep -q "ORA-27102: out of memory" "$logfile"; then
        echo " -> REASON : ORA-27102: out of memory"
        echo " -> CAUSE  : Requested SGA exceeds available OS RAM, HugePages, or /dev/shm."
        echo " -> ACTION : Check 'free -g' or '/etc/security/limits.conf' (memlock) and lower SGA."
    elif grep -q "ORA-00821" "$logfile"; then
        echo " -> REASON : ORA-00821: Specified value of sga_target is too small"
        echo " -> ACTION : Increase sga_target (e.g., 12G)."
    elif grep -q "ORA-19502" "$logfile"; then
        echo " -> REASON : ORA-19502: Write error on file (Target disk is full or permission denied)."
        echo " -> ACTION : Check 'df -h' on target datafiles/FRA mountpoints."
    elif grep -q "ORA-19809" "$logfile"; then
        echo " -> REASON : ORA-19809: FRA (db_recovery_file_dest_size) is full."
        echo " -> ACTION : Increase FRA Max Size."
    elif grep -q "ORA-01152" "$logfile" || grep -q "ORA-01194" "$logfile"; then
        echo " -> REASON : Incomplete recovery / Datafiles need more archived logs to be consistent."
        echo " -> ACTION : Ensure all required archivelog backups exist in backup 'logs' directories."
    else
        echo " -> Last 20 lines of $logfile:"
        tail -n 20 "$logfile"
    fi
    echo "=================================================================="
    exit 1
}

echo "=================================================================="
echo "     Oracle RMAN Zero-To-Hero Restore & Recovery Automation       "
echo "              (Supports Level 0 + Incremental Level 1)            "
echo "=================================================================="

# بررسی متغیرهای محیطی اوراکل
if [ -z "$ORACLE_HOME" ]; then
    echo "[ERROR] ORACLE_HOME is not set! Please load your Oracle profile first."
    exit 1
fi

# دریافت ORACLE_SID و ORACLE_UNQNAME
read -p "1. Enter Target ORACLE_SID (e.g., exampledb)              : " RAW_SID
export ORACLE_SID=$(clean_input "$RAW_SID")

read -p "2. Enter DB_UNIQUE_NAME / ORACLE_UNQNAME [default: $ORACLE_SID]: " RAW_UNQNAME
export ORACLE_UNQNAME=$(clean_input "${RAW_UNQNAME:-$ORACLE_SID}")
DB_DIR_NAME="${ORACLE_UNQNAME^^}"

# دریافت مسیر بکاپ Level 0
read -p "3. Enter Level 0 Backup Base Path (e.g., /u01/20261031)   : " RAW_L0_BASE
L0_BASE=$(clean_input "$RAW_L0_BASE")
L0_BASE=${L0_BASE%/}

if [ ! -d "$L0_BASE" ]; then
    echo "[ERROR] Level 0 Backup directory '$L0_BASE' does not exist!"
    exit 1
fi

# دریافت مسیر(های) بکاپ Level 1 (اختیاری)
echo "   [Optional] If you have Level 1 backup(s), enter path(s) below."
echo "   (For multiple Level 1 folders, separate with space: e.g., /u01/20261101 /u01/20261102)"
read -p "4. Enter Level 1 Backup Path(s) [Press Enter if NONE]     : " RAW_L1_PATHS

LATEST_BKP_DIR="$L0_BASE"
VALID_L1_DIRS=()

if [ -n "$RAW_L1_PATHS" ]; then
    for dir in $RAW_L1_PATHS; do
        clean_dir=$(clean_input "$dir")
        clean_dir=${clean_dir%/}
        if [ ! -d "$clean_dir" ]; then
            echo "[ERROR] Level 1 directory '$clean_dir' does not exist!"
            exit 1
        fi
        VALID_L1_DIRS+=("$clean_dir")
        LATEST_BKP_DIR="$clean_dir"
    done
fi

# جستجوی SPFILE و Controlfile در جدیدترین پوشه بکاپ
SPFILE_BKP=$(find "$LATEST_BKP_DIR/spfile" -type f 2>/dev/null | head -n 1 || true)
CTL_BKP=$(find "$LATEST_BKP_DIR/controlfile" -type f 2>/dev/null | head -n 1 || true)

if [ -z "$SPFILE_BKP" ]; then
    SPFILE_BKP=$(find "$L0_BASE/spfile" -type f 2>/dev/null | head -n 1 || true)
fi
if [ -z "$CTL_BKP" ]; then
    CTL_BKP=$(find "$L0_BASE/controlfile" -type f 2>/dev/null | head -n 1 || true)
fi

if [ -z "$SPFILE_BKP" ] || [ -z "$CTL_BKP" ]; then
    echo "[ERROR] Could not find spfile or controlfile backup pieces inside:"
    echo "        $LATEST_BKP_DIR or $L0_BASE"
    exit 1
fi

echo "   -> ORACLE_SID               : $ORACLE_SID"
echo "   -> DB_UNIQUE_NAME           : $ORACLE_UNQNAME (Dir: $DB_DIR_NAME)"
echo "   -> Level 0 Backup Dir       : $L0_BASE"
if [ ${#VALID_L1_DIRS[@]} -gt 0 ]; then
    echo "   -> Level 1 Backup Dir(s)    : ${VALID_L1_DIRS[*]}"
fi
echo "   -> Selected SPFILE Backup   : $SPFILE_BKP"
echo "   -> Selected Controlfile Bkp : $CTL_BKP"
echo "------------------------------------------------------------------"

read -p "5. Enter sga_target (e.g., 12G)                           : " RAW_SGA_TARGET
SGA_TARGET=$(format_mem "$RAW_SGA_TARGET")

read -p "6. Enter sga_max_size (e.g., 12G)                         : " RAW_SGA_MAX
SGA_MAX=$(format_mem "$RAW_SGA_MAX")

read -p "7. Enter pga_aggregate_target (e.g., 6G)                  : " RAW_PGA_TARGET
PGA_TARGET=$(format_mem "$RAW_PGA_TARGET")

read -p "8. Enter pga_aggregate_limit (e.g., 12G)                  : " RAW_PGA_LIMIT
PGA_LIMIT=$(format_mem "$RAW_PGA_LIMIT")
echo "------------------------------------------------------------------"

read -p "9. Use OMF (Oracle Managed Files)? (y/n) [default: y]     : " RAW_IS_OMF
IS_OMF=$(clean_input "${RAW_IS_OMF:-y}")

if [[ "$IS_OMF" =~ ^[Yy]$ ]]; then
    DEFAULT_OMF="/u02/oradata"
    read -p "   -> Enter OMF Base Path (default: $DEFAULT_OMF): " RAW_OMF_DEST
    OMF_DEST=$(clean_input "${RAW_OMF_DEST:-$DEFAULT_OMF}")
    OMF_DEST=${OMF_DEST%/}
    mkdir -p "$OMF_DEST"
    TARGET_DATA_DIR="$OMF_DEST"
    DB_ROOT_DIR="${OMF_DEST}/${DB_DIR_NAME}"
else
    DEFAULT_NON_OMF="/u02/oradata/${DB_DIR_NAME}"
    read -p "   -> Enter Target Path for Datafiles/Redo (default: $DEFAULT_NON_OMF): " RAW_NON_OMF_DEST
    NON_OMF_DEST=$(clean_input "${RAW_NON_OMF_DEST:-$DEFAULT_NON_OMF}")
    NON_OMF_DEST=${NON_OMF_DEST%/}
    mkdir -p "$NON_OMF_DEST"
    TARGET_DATA_DIR="$NON_OMF_DEST"
    DB_ROOT_DIR="$NON_OMF_DEST"
fi
echo "------------------------------------------------------------------"

read -p "10. Configure Fast Recovery Area (FRA)? (y/n) [default: y]: " RAW_USE_FRA
USE_FRA=$(clean_input "${RAW_USE_FRA:-y}")

if [[ "$USE_FRA" =~ ^[Yy]$ ]]; then
    DEFAULT_FRA="/u03/fra"
    read -p "   -> Enter FRA Path (default: $DEFAULT_FRA): " RAW_FRA_DEST
    FRA_DEST=$(clean_input "${RAW_FRA_DEST:-$DEFAULT_FRA}")
    FRA_DEST=${FRA_DEST%/}
    mkdir -p "$FRA_DEST"

    read -p "   -> Enter FRA Max Size (e.g., 100G) [default: 100G]: " RAW_FRA_SIZE
    FRA_SIZE=$(format_mem "${RAW_FRA_SIZE:-100G}")
fi
echo "------------------------------------------------------------------"

DEFAULT_AUDIT="/u01/app/oracle/admin/${ORACLE_UNQNAME}/adump"
read -p "11. Enter Audit Directory (default: $DEFAULT_AUDIT): " RAW_AUDIT_DIR
AUDIT_DIR=$(clean_input "${RAW_AUDIT_DIR:-$DEFAULT_AUDIT}")
mkdir -p "$AUDIT_DIR"

read -p "12. Enter RMAN Parallel Channels [default: 4]: " RAW_CHANNELS
RMAN_CHANNELS=$(clean_input "${RAW_CHANNELS:-4}")
if ! [[ "$RMAN_CHANNELS" =~ ^[1-9][0-9]*$ ]]; then
    RMAN_CHANNELS=4
fi

LOG_FILE="/tmp/rman_restore_${ORACLE_SID}_$(date +%Y%m%d_%H%M%S).log"
echo "=================================================================="
echo "All steps are being logged to: $LOG_FILE"
echo "=================================================================="

# ==============================================================================
# فاز ۱: خاموش کردن خودکار Instance قبلی، پاکسازی و استخراج SPFILE
# ==============================================================================
echo ""
echo "⚠️  WARNING: instance '${ORACLE_SID}' on this server will be SHUTDOWN ABORT,"
echo "    its spfile/init file and the target control files will be DELETED,"
echo "    and the database will be overwritten by the backup."
read -p "    Type the ORACLE_SID again to continue: " CONFIRM_SID
if [ "$(clean_input "$CONFIRM_SID")" != "$ORACLE_SID" ]; then
    echo "[ABORTED] Confirmation did not match. Nothing was changed on the database."
    exit 1
fi

echo "[Phase 1/6] Auto-cleaning previous state & Extracting SPFILE..."
TEMP_PFILE="/tmp/init_${ORACLE_SID}_restore.ora"
FINAL_SPFILE="${ORACLE_HOME}/dbs/spfile${ORACLE_SID}.ora"
INIT_DEFAULT="${ORACLE_HOME}/dbs/init${ORACLE_SID}.ora"

sqlplus -s / as sysdba <<EOF >> "$LOG_FILE" 2>&1 || true
SHUTDOWN ABORT;
EXIT;
EOF

rm -f "$FINAL_SPFILE" "$INIT_DEFAULT" "$TEMP_PFILE"

if ! rman target / <<EOF >> "$LOG_FILE" 2>&1
STARTUP FORCE NOMOUNT;
RESTORE SPFILE TO PFILE '$TEMP_PFILE' FROM '$SPFILE_BKP';
SHUTDOWN ABORT;
EOF
then
    check_and_explain_error "Phase 1 (Extracting SPFILE)" "$LOG_FILE"
fi
echo "   -> SPFILE extracted to $TEMP_PFILE successfully."

# ==============================================================================
# فاز ۲: بررسی‌کننده هوشمند (PRE-FLIGHT CHECKER) و بازنویسی PFILE
# ==============================================================================
echo "[Phase 2/6] Running Parameter Checker & Sanitizing PFILE..."

ORIG_PROCS=$(grep -i "\.processes=" "$TEMP_PFILE" | awk -F"=" '{print $2}' | tr -d ' \r\n' | tail -n 1 || true)
ORIG_PROCS=${ORIG_PROCS:-300}

PGA_TARGET_MB=$(to_mb "$PGA_TARGET")
PGA_LIMIT_MB=$(to_mb "$PGA_LIMIT")

MIN_LIMIT_BY_PROC=$(( ORIG_PROCS * 3 ))
MIN_LIMIT_BY_PGA=$(( PGA_TARGET_MB * 2 ))

if [ "$MIN_LIMIT_BY_PROC" -gt "$MIN_LIMIT_BY_PGA" ]; then
    REQ_LIMIT_MB=$MIN_LIMIT_BY_PROC
else
    REQ_LIMIT_MB=$MIN_LIMIT_BY_PGA
fi

OVERRIDE_PROCS=""

if [ "$PGA_LIMIT_MB" -lt "$REQ_LIMIT_MB" ]; then
    MAX_ALLOWED_PROCS=$(( PGA_LIMIT_MB / 3 ))
    echo ""
    echo "   ⚠️  [PARAMETER CHECKER WARNING - ORA-00093 DETECTED] ⚠️"
    echo "   ------------------------------------------------------------------"
    echo "   * What happened : You set pga_aggregate_limit = ${PGA_LIMIT} (${PGA_LIMIT_MB}M)."
    echo "                     However, source SPFILE has processes = ${ORIG_PROCS}."
    echo "   * Why it fails  : Oracle enforces pga_aggregate_limit >= (processes * 3MB) AND >= (2 * pga_target)."
    echo "                     With processes=${ORIG_PROCS}, Oracle requires at least ${REQ_LIMIT_MB}M!"
    echo "   ------------------------------------------------------------------"
    echo "   How should we fix this right now?"
    echo "     [1] Auto-fix: keep your values where possible (Recommended)"
    echo "     [2] Keep source processes=${ORIG_PROCS}, and auto-increase pga_aggregate_limit to ${REQ_LIMIT_MB}M"
    echo "     [3] Enter custom values manually"
    read -p "   Select an option [1/2/3] (default: 1): " FIX_CHOICE
    FIX_CHOICE=$(clean_input "${FIX_CHOICE:-1}")

    if [ "$FIX_CHOICE" == "2" ]; then
        PGA_LIMIT="${REQ_LIMIT_MB}M"
        echo "   -> Fixed: pga_aggregate_limit increased to $PGA_LIMIT."
    elif [ "$FIX_CHOICE" == "3" ]; then
        read -p "      Enter new 'processes' value (max $MAX_ALLOWED_PROCS for ${PGA_LIMIT}): " OVERRIDE_PROCS
        OVERRIDE_PROCS=$(clean_input "$OVERRIDE_PROCS")
        read -p "      Enter new 'pga_aggregate_limit' (e.g., 24G): " NEW_PL
        PGA_LIMIT=$(format_mem "$NEW_PL")
    else
        # Lowering processes cannot satisfy the 2 * pga_target rule, so raise the limit first
        if [ "$PGA_LIMIT_MB" -lt "$MIN_LIMIT_BY_PGA" ]; then
            PGA_LIMIT_MB=$MIN_LIMIT_BY_PGA
            PGA_LIMIT="${PGA_LIMIT_MB}M"
            echo "   -> Fixed: pga_aggregate_limit raised to $PGA_LIMIT (2 * pga_target)."
        fi
        # Lower processes only if it is still too high for the limit (never raise it)
        if [ "$PGA_LIMIT_MB" -lt "$MIN_LIMIT_BY_PROC" ]; then
            OVERRIDE_PROCS=$(( PGA_LIMIT_MB / 3 ))
            if [ "$OVERRIDE_PROCS" -gt 1500 ]; then
                OVERRIDE_PROCS=1500
            fi
            echo "   -> Fixed: 'processes' lowered to $OVERRIDE_PROCS."
        fi
    fi
    echo ""
fi

sed -i -E '/db_unique_name|service_names|sga_target|sga_max_size|memory_target|memory_max_target|pga_aggregate_target|pga_aggregate_limit|large_pool_size|shared_pool_size|db_cache_size|streams_pool_size|java_pool_size|__sga_target|__pga_aggregate_target|__shared_pool_size|__db_cache_size|__large_pool_size|__java_pool_size|__streams_pool_size|control_files|audit_file_dest|db_create_file_dest|db_create_online_log_dest|db_recovery_file_dest|db_recovery_file_dest_size|log_archive_dest_|fal_server|fal_client|dg_broker|local_listener|remote_listener|cluster_database/Id' "$TEMP_PFILE"

if [ -n "$OVERRIDE_PROCS" ]; then
    sed -i -E '/processes|sessions|transactions/Id' "$TEMP_PFILE"
    echo "*.processes=${OVERRIDE_PROCS}" >> "$TEMP_PFILE"
fi

# تنظیم مسیر Multiplex برای Controlfileها بین مسیر دیتا (/u02) و مسیر FRA (/u03)
CTL_DIR1="${DB_ROOT_DIR}/controlfile"
mkdir -p "$CTL_DIR1"
rm -f "${CTL_DIR1}/control01.ctl"

if [[ "$USE_FRA" =~ ^[Yy]$ ]]; then
    CTL_DIR2="${FRA_DEST}/${DB_DIR_NAME}/controlfile"
    mkdir -p "$CTL_DIR2"
    rm -f "${CTL_DIR2}/control02.ctl"
    CTL_PARAM="'${CTL_DIR1}/control01.ctl','${CTL_DIR2}/control02.ctl'"
else
    rm -f "${CTL_DIR1}/control02.ctl"
    CTL_PARAM="'${CTL_DIR1}/control01.ctl','${CTL_DIR1}/control02.ctl'"
fi

cat <<EOF >> "$TEMP_PFILE"

# --- Custom Settings Injected by Restore Script ---
*.db_unique_name='${ORACLE_UNQNAME}'
*.service_names='${ORACLE_UNQNAME}'
*.sga_max_size=${SGA_MAX}
*.sga_target=${SGA_TARGET}
*.pga_aggregate_target=${PGA_TARGET}
*.pga_aggregate_limit=${PGA_LIMIT}
*.audit_file_dest='${AUDIT_DIR}'
*.control_files=${CTL_PARAM}
EOF

if [[ "$IS_OMF" =~ ^[Yy]$ ]]; then
    echo "*.db_create_file_dest='${OMF_DEST}'" >> "$TEMP_PFILE"
    echo "*.db_create_online_log_dest_1='${OMF_DEST}'" >> "$TEMP_PFILE"
    if [[ "$USE_FRA" =~ ^[Yy]$ ]]; then
        echo "*.db_create_online_log_dest_2='${FRA_DEST}'" >> "$TEMP_PFILE"
    fi
fi

if [[ "$USE_FRA" =~ ^[Yy]$ ]]; then
    echo "*.db_recovery_file_dest='${FRA_DEST}'" >> "$TEMP_PFILE"
    echo "*.db_recovery_file_dest_size=${FRA_SIZE}" >> "$TEMP_PFILE"
fi

DIAG_DIR=$(grep -i "diagnostic_dest" "$TEMP_PFILE" | awk -F"'" '{print $2}' | tail -n 1 || true)
if [ -n "$DIAG_DIR" ]; then
    mkdir -p "$DIAG_DIR"
fi

echo "   -> PFILE customized and OS directories verified."

# ==============================================================================
# فاز ۳: ساخت SPFILE نهایی و استارت دیتابیس در حالت NOMOUNT
# ==============================================================================
echo "[Phase 3/6] Creating Production SPFILE & Starting Instance in NOMOUNT..."

if ! sqlplus -s / as sysdba <<EOF >> "$LOG_FILE" 2>&1
WHENEVER SQLERROR EXIT FAILURE
CREATE SPFILE='$FINAL_SPFILE' FROM PFILE='$TEMP_PFILE';
STARTUP FORCE NOMOUNT;
EXIT;
EOF
then
    check_and_explain_error "Phase 3 (Starting Instance with New SPFILE)" "$LOG_FILE"
fi
echo "   -> Instance started in NOMOUNT using new SPFILE."

# ==============================================================================
# فاز ۴: بازیابی Controlfile، بردن به حالت MOUNT و Catalog کردن Level 0 + Level 1
# ==============================================================================
echo "[Phase 4/6] Restoring Controlfile, Mounting & Cataloging All Backups..."

CAT_CMD_FILE="/tmp/rman_catalog_${ORACLE_SID}.rcv"
cat <<EOF > "$CAT_CMD_FILE"
RESTORE CONTROLFILE FROM '$CTL_BKP';
ALTER DATABASE MOUNT;
CATALOG START WITH '$L0_BASE/' NOPROMPT;
EOF

if [ ${#VALID_L1_DIRS[@]} -gt 0 ]; then
    for l1_dir in "${VALID_L1_DIRS[@]}"; do
        echo "CATALOG START WITH '$l1_dir/' NOPROMPT;" >> "$CAT_CMD_FILE"
    done
fi

cat <<EOF >> "$CAT_CMD_FILE"
CROSSCHECK BACKUP;
DELETE NOPROMPT EXPIRED BACKUP;
EOF

if ! rman target / cmdfile="$CAT_CMD_FILE" >> "$LOG_FILE" 2>&1
then
    check_and_explain_error "Phase 4 (Restoring Controlfile & Cataloging)" "$LOG_FILE"
fi
echo "   -> Database Mounted and all backup directories cataloged."

# ==============================================================================
# فاز ۵: اجرای عملیات Restore (Level 0) و Recover (Level 1 + Archivelogs)
# ==============================================================================
echo "[Phase 5/6] Generating Multi-Channel RMAN Script ($RMAN_CHANNELS channels) & Restoring..."
echo "            (RMAN will restore L0, apply L1 & logs. Run: tail -f $LOG_FILE)"

RMAN_CMD_FILE="/tmp/rman_restore_${ORACLE_SID}.rcv"
echo "RUN {" > "$RMAN_CMD_FILE"

# تخصیص کانال‌های موازی برای افزایش سرعت Restore
for (( i=1; i<=RMAN_CHANNELS; i++ )); do
    echo "  ALLOCATE CHANNEL ch${i} DEVICE TYPE DISK;" >> "$RMAN_CMD_FILE"
done

if [[ "$IS_OMF" =~ ^[Yy]$ ]]; then
    echo "  SET NEWNAME FOR DATABASE TO NEW;" >> "$RMAN_CMD_FILE"
else
    # نام‌گذاری یکتا و بدون تداخل بر اساس شماره فایل برای محیط‌های Non-OMF
    sqlplus -s / as sysdba <<EOF >> "$RMAN_CMD_FILE"
SET HEADING OFF FEEDBACK OFF PAGESIZE 0 LINESIZE 500 TRIMOUT ON TRIMSPOOL ON
SELECT '  SET NEWNAME FOR DATAFILE ' || FILE# || ' TO ''' || '${NON_OMF_DEST}/data_' || FILE# || '.dbf'';' FROM V\$DATAFILE;
SELECT '  SET NEWNAME FOR TEMPFILE ' || FILE# || ' TO ''' || '${NON_OMF_DEST}/temp_' || FILE# || '.dbf'';' FROM V\$TEMPFILE;
EXIT;
EOF
fi

cat <<EOF >> "$RMAN_CMD_FILE"
  RESTORE DATABASE;
  SWITCH DATAFILE ALL;
  SWITCH TEMPFILE ALL;
  RECOVER DATABASE;
EOF

for (( i=1; i<=RMAN_CHANNELS; i++ )); do
    echo "  RELEASE CHANNEL ch${i};" >> "$RMAN_CMD_FILE"
done

echo "}" >> "$RMAN_CMD_FILE"

# اجرای RMAN و بررسی دقیق خطاهای واقعی (جدا کردن خطای عادی RMAN-06054 از خطاهای واقعی)
RMAN_PHASE5_LOG="/tmp/rman_phase5_${ORACLE_SID}.log"
RMAN_RC=0
rman target / cmdfile="$RMAN_CMD_FILE" > "$RMAN_PHASE5_LOG" 2>&1 || RMAN_RC=$?
cat "$RMAN_PHASE5_LOG" >> "$LOG_FILE"

# Only RMAN-06054 (no more archived logs) is acceptable. Any other error code stops the script.
if [ "$RMAN_RC" -ne 0 ]; then
    OTHER_ERRORS=$(grep -oE "(RMAN|ORA)-[0-9]{5}" "$RMAN_PHASE5_LOG" | grep -vE "RMAN-00569|RMAN-00571|RMAN-03002|RMAN-06054" | sort -u || true)
    if [ -n "$OTHER_ERRORS" ] || ! grep -q "RMAN-06054" "$RMAN_PHASE5_LOG"; then
        check_and_explain_error "Phase 5 (Datafile Restore / Media Recovery)" "$RMAN_PHASE5_LOG"
    fi
fi

echo "   -> Level 0 Restored, Level 1 Incremental & Archivelogs applied."

# ==============================================================================
# فاز ۶: اصلاح مسیر Redo Log ها و باز کردن دیتابیس (OPEN RESETLOGS)
# ==============================================================================
echo "[Phase 6/6] Reconfiguring Online Redo Logs & Opening Database..."

if [[ "$IS_OMF" =~ ^[Yy]$ ]]; then
    # در حالت OMF از RENAME FILE استفاده نمی‌کنیم تا اوراکل هنگام OPEN RESETLOGS
    # ریدولاگ‌ها را به صورت خودکار و Multiplex در /u02 و /u03 بسازد
    echo "   -> OMF mode active: Oracle will auto-create multiplexed Redo Logs across Data & FRA."
else
    # در حالت Non-OMF تغییر نام یکتا و بدون تداخل برای تک‌تک اعضای گروه‌های Redo Log
    REDO_PREP_SQL="/tmp/prep_redo_${ORACLE_SID}.sql"
    mkdir -p "${DB_ROOT_DIR}/onlinelog"

    sqlplus -s / as sysdba <<EOF > "$REDO_PREP_SQL"
SET HEADING OFF FEEDBACK OFF PAGESIZE 0 LINESIZE 500 TRIMOUT ON TRIMSPOOL ON
SELECT 'ALTER DATABASE RENAME FILE ''' || MEMBER || ''' TO ''' || '${DB_ROOT_DIR}/onlinelog/redo_g' || GROUP# || '_m' || ROW_NUMBER() OVER (PARTITION BY GROUP# ORDER BY MEMBER) || '.log'';' FROM V\$LOGFILE;
SELECT 'ALTER DATABASE CLEAR LOGFILE GROUP ' || GROUP# || ';' FROM V\$LOG;
EXIT;
EOF

    sqlplus -s / as sysdba <<EOF >> "$LOG_FILE" 2>&1
WHENEVER SQLERROR CONTINUE
@$REDO_PREP_SQL
EXIT;
EOF
fi

if ! sqlplus -s / as sysdba <<EOF >> "$LOG_FILE" 2>&1
WHENEVER SQLERROR EXIT FAILURE
ALTER DATABASE OPEN RESETLOGS;
DECLARE
  v_cdb VARCHAR2(10);
BEGIN
  SELECT CDB INTO v_cdb FROM V\$DATABASE;
  IF v_cdb = 'YES' THEN
    EXECUTE IMMEDIATE 'ALTER PLUGGABLE DATABASE ALL OPEN';
  END IF;
END;
/
EXIT;
EOF
then
    check_and_explain_error "Phase 6 (Opening Database with RESETLOGS)" "$LOG_FILE"
fi

echo "   -> Database opened with RESETLOGS successfully!"

echo "=================================================================="
echo "                   FINAL VERIFICATION                             "
echo "=================================================================="

sqlplus -s / as sysdba <<EOF
SET LINESIZE 220 PAGESIZE 100
SET SERVEROUTPUT ON
COL INSTANCE_NAME FOR A15
COL DB_UNIQUE_NAME FOR A18
COL STATUS FOR A12
COL OPEN_MODE FOR A18
COL LOG_MODE FOR A15
COL CHECKPOINT_CHANGE# FOR 999999999999999

PROMPT --- 1. Instance & Database Status ---
SELECT i.INSTANCE_NAME, d.NAME AS DB_NAME, d.DB_UNIQUE_NAME, i.STATUS, d.OPEN_MODE, d.LOG_MODE, d.CHECKPOINT_CHANGE#
FROM V\$INSTANCE i, V\$DATABASE d;

PROMPT --- 2. Pluggable Databases (If CDB) ---
VAR pdb_rc REFCURSOR
DECLARE
  v_cdb VARCHAR2(10);
BEGIN
  SELECT CDB INTO v_cdb FROM V\$DATABASE;
  IF v_cdb = 'YES' THEN
    OPEN :pdb_rc FOR 'SELECT CON_ID, NAME, OPEN_MODE, RESTRICTED FROM V\$PDBS';
  ELSE
    DBMS_OUTPUT.PUT_LINE('Non-CDB Architecture (No Pluggable Databases).');
    OPEN :pdb_rc FOR 'SELECT NULL AS CON_ID, NULL AS NAME, NULL AS OPEN_MODE, NULL AS RESTRICTED FROM DUAL WHERE 1=0';
  END IF;
END;
/
PRINT pdb_rc

PROMPT --- 3. Physical Files Layout (Datafiles, Tempfiles, Redo Logs, Controlfiles) ---
COL TYPE FOR A12
COL PATH FOR A95
SELECT 'DATAFILE' AS TYPE, NAME AS PATH FROM V\$DATAFILE
UNION ALL
SELECT 'TEMPFILE' AS TYPE, NAME AS PATH FROM V\$TEMPFILE
UNION ALL
SELECT 'REDO_LOG' AS TYPE, MEMBER AS PATH FROM V\$LOGFILE
UNION ALL
SELECT 'CONTROLFILE' AS TYPE, NAME AS PATH FROM V\$CONTROLFILE;

PROMPT --- 4. Total Restored Size (GB) ---
SELECT ROUND(SUM(BYTES)/1024/1024/1024, 2) AS TOTAL_DB_SIZE_GB FROM V\$DATAFILE;

PROMPT --- 5. Key Parameters ---
SHOW PARAMETER db_unique_name;
SHOW PARAMETER processes;
SHOW PARAMETER sga_target;
SHOW PARAMETER pga_aggregate;
SHOW PARAMETER db_create_file_dest;
SHOW PARAMETER db_recovery_file_dest;
SHOW PARAMETER control_files;
EXIT;
EOF

echo "=================================================================="
echo " ✅ Restore & Recovery Completed! Full log saved in: $LOG_FILE"
echo "=================================================================="
