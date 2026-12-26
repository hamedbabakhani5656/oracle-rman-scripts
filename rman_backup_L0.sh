#!/bin/bash

source /home/oracle/.bash_profile

BACKUP_BASE=/u01/backup/RMAN-LEVEL0
DATE=$(date +"%Y%m%d_%H%M%S")
BACKUP_DIR=${BACKUP_BASE}/${DATE}

DATA_DIR=${BACKUP_DIR}/datafiles
CTL_DIR=${BACKUP_DIR}/controlfile
SPFILE_DIR=${BACKUP_DIR}/spfile
LOG_DIR=${BACKUP_DIR}/logs
LOGFILE=${LOG_DIR}/rman_backup_${DATE}.log
MAINT_LOG=${LOG_DIR}/rman_maintenance_${DATE}.log

mkdir -p "${DATA_DIR}" "${CTL_DIR}" "${SPFILE_DIR}" "${LOG_DIR}" || exit 1
chmod 750 "${BACKUP_DIR}" "${DATA_DIR}" "${CTL_DIR}" "${SPFILE_DIR}" "${LOG_DIR}"

# ---------- Step 1: Backup ----------
if ! rman target / log="${LOGFILE}" <<EOF
RUN {
    ALLOCATE CHANNEL ch1 DEVICE TYPE DISK;
    ALLOCATE CHANNEL ch2 DEVICE TYPE DISK;
    ALLOCATE CHANNEL ch3 DEVICE TYPE DISK;
    ALLOCATE CHANNEL ch4 DEVICE TYPE DISK;

    BACKUP AS COMPRESSED BACKUPSET INCREMENTAL LEVEL 0 DATABASE
        TAG 'LEVEL0_FULL' FORMAT '${DATA_DIR}/FULL_%d_%T_%U.bkp'
        PLUS ARCHIVELOG
        TAG 'ARCHIVELOG' FORMAT '${DATA_DIR}/ARCH_%d_%T_%U.bkp';

    BACKUP SPFILE TAG 'SPFILE' FORMAT '${SPFILE_DIR}/SPFILE_%d_%T_%U.bkp';
    BACKUP CURRENT CONTROLFILE TAG 'CONTROLFILE' FORMAT '${CTL_DIR}/CTL_%d_%T_%U.bkp';
}
EXIT;
EOF
then
    echo "[ERROR] Backup FAILED. Old backups were NOT deleted. See: ${LOGFILE}" >&2
    exit 1
fi

# ---------- Step 2: Maintenance (only after a successful backup) ----------
if ! rman target / log="${MAINT_LOG}" <<EOF
CROSSCHECK BACKUP;
CROSSCHECK ARCHIVELOG ALL;
DELETE NOPROMPT EXPIRED BACKUP;
DELETE NOPROMPT EXPIRED ARCHIVELOG ALL;
DELETE NOPROMPT OBSOLETE;
RESTORE DATABASE VALIDATE;
LIST BACKUP SUMMARY;
EXIT;
EOF
then
    echo "[ERROR] Maintenance/validation FAILED. See: ${MAINT_LOG}" >&2
    exit 1
fi

echo "[OK] Level 0 backup completed: ${BACKUP_DIR}"
