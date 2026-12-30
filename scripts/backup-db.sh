#!/bin/bash
set -euo pipefail

# =============================================================================
# PostgreSQL Database Backup Script
# =============================================================================
# This script creates compressed backups of the PostgreSQL database using
# pg_dump with gzip compression. It implements a retention policy to
# automatically delete old backups.
#
# Usage:
#   ./scripts/backup-db.sh
#
# Environment Variables:
#   BACKUP_DIR     - 백업 파일 저장 디렉터리 (기본값: ./backups)
#   DB_NAME        - 백업 대상 데이터베이스 이름 (폴백: PGDATABASE, 기본값: ai_afterschool)
#   DB_USER        - pg_dump 접속 사용자 (폴백: PGUSER, 기본값: postgres)
#   DB_HOST        - 데이터베이스 호스트 (폴백: PGHOST, 기본값: localhost)
#   DB_PORT        - 데이터베이스 포트 (폴백: PGPORT, 기본값: 5432)
#   PGPASSWORD     - pg_dump/psql 표준 비밀번호 환경변수
#   RETENTION_DAYS - 백업 보관 일수 (기본값: 30)
#
# Exit Codes:
#   0 - Success
#   1 - Backup failed
#   2 - Verification failed
# =============================================================================

# 기본 환경변수 설정 (DB_* 및 PostgreSQL 표준 PG* 환경변수 모두 지원)
BACKUP_DIR="${BACKUP_DIR:-./backups}"
DB_NAME="${DB_NAME:-${PGDATABASE:-ai_afterschool}}"
DB_USER="${DB_USER:-${PGUSER:-postgres}}"
DB_HOST="${DB_HOST:-${PGHOST:-localhost}}"
DB_PORT="${DB_PORT:-${PGPORT:-5432}}"
RETENTION_DAYS="${RETENTION_DAYS:-30}"

# Generate timestamp for backup filename
DATE=$(date +%Y-%m-%d_%H-%M-%S)
BACKUP_FILE="$BACKUP_DIR/${DB_NAME}-${DATE}.sql.gz"

# Logging function
log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $*"
}

# Error handling
trap 'log "ERROR: Script failed at line $LINENO"' ERR

log "Starting database backup: ${DB_NAME}@${DB_HOST}:${DB_PORT}"
log "Backup file: $BACKUP_FILE"
log "Retention period: $RETENTION_DAYS days"

# Create backup directory if it doesn't exist
mkdir -p "$BACKUP_DIR"
log "Backup directory: $BACKUP_DIR"

# docker.sock 없이 내부 네트워크 pg_dump 클라이언트로 직접 백업 및 압축 수행
log "Running pg_dump..."
if pg_dump -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" | gzip > "$BACKUP_FILE"; then
    BACKUP_SIZE=$(du -h "$BACKUP_FILE" | cut -f1)
    log "Backup completed successfully: $BACKUP_FILE ($BACKUP_SIZE)"
else
    rm -f "$BACKUP_FILE"
    log "ERROR: Backup failed"
    exit 1
fi

# Verify backup file was created and is not empty
if [ ! -s "$BACKUP_FILE" ]; then
    log "ERROR: Backup file is empty or does not exist"
    exit 1
fi

# Verify gzip integrity
if ! gzip -t "$BACKUP_FILE" 2>/dev/null; then
    log "ERROR: Backup file integrity check failed"
    rm -f "$BACKUP_FILE"
    exit 1
fi
log "Backup file integrity verified"

# Clean up old backups based on retention policy
log "Cleaning up backups older than $RETENTION_DAYS days..."
DELETED_COUNT=$(find "$BACKUP_DIR" -name "${DB_NAME}-*.sql.gz" -mtime +"$RETENTION_DAYS" -print -delete | wc -l)
if [ "$DELETED_COUNT" -gt 0 ]; then
    log "Deleted $DELETED_COUNT old backup(s)"
else
    log "No old backups to delete"
fi

# List current backups
BACKUP_COUNT=$(ls -1 "$BACKUP_DIR"/${DB_NAME}-*.sql.gz 2>/dev/null | wc -l)
log "Total backups in storage: $BACKUP_COUNT"

# 백업 후 네트워크 psql 클라이언트로 데이터베이스 연결 상태 검증
log "Verifying database connectivity..."
if psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -c "SELECT 1" > /dev/null 2>&1; then
    log "Database connectivity verified"
else
    log "ERROR: Database connectivity check failed"
    exit 2
fi

log "Backup process completed successfully"
exit 0
