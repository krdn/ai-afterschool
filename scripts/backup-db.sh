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

# 파일명 인자 분리·경로 이탈·와일드카드(*, ?, [])·옵션 오인(-) 방지를 위해 접두사를 ASCII 안전 문자로 정규화
BACKUP_DIR="${BACKUP_DIR%/}"
BACKUP_DIR="${BACKUP_DIR:-/}"
SAFE_DB_NAME="${DB_NAME//[^abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-]/_}"
while [[ "$SAFE_DB_NAME" == [.-]* ]]; do
    SAFE_DB_NAME="_${SAFE_DB_NAME#?}"
done
if [ -z "$SAFE_DB_NAME" ]; then
    SAFE_DB_NAME="database"
fi

# 백업 파일 경로 및 동일 디렉터리 내 원자적 교체용 임시 파일 경로
DATE=$(date +%Y-%m-%d_%H-%M-%S)
BACKUP_FILE="${BACKUP_DIR}/${SAFE_DB_NAME}-${DATE}.sql.gz"
TEMP_BACKUP_FILE=""

# Logging function
log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $*"
}

# 비정상 종료 시 미완성 임시 백업 파일 자동 정리
cleanup() {
    if [ -n "${TEMP_BACKUP_FILE:-}" ] && [ -e "$TEMP_BACKUP_FILE" ]; then
        rm -f "$TEMP_BACKUP_FILE"
    fi
}
trap cleanup EXIT
trap 'log "ERROR: Script failed at line $LINENO"' ERR

if ! [[ "$RETENTION_DAYS" =~ ^[0-9]+$ ]]; then
    log "ERROR: Invalid RETENTION_DAYS value: $RETENTION_DAYS"
    exit 1
fi

log "Starting database backup: ${DB_NAME}@${DB_HOST}:${DB_PORT}"
log "Backup file: $BACKUP_FILE"
log "Retention period: $RETENTION_DAYS days"

# Create backup directory if it doesn't exist
mkdir -p "$BACKUP_DIR"
log "Backup directory: $BACKUP_DIR"
TEMP_BACKUP_FILE="${BACKUP_DIR}/.${SAFE_DB_NAME}-${DATE}.$$.sql.gz.tmp"

# 호스트 데몬 소켓 마운트 없이 내부 네트워크 pg_dump 클라이언트로 임시 파일에 먼저 백업 및 압축 수행
log "Running pg_dump..."
if ! pg_dump -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" | gzip > "$TEMP_BACKUP_FILE"; then
    rm -f "$TEMP_BACKUP_FILE"
    log "ERROR: Backup failed"
    exit 1
fi

# 임시 백업 파일 비어 있음 여부 확인
if [ ! -s "$TEMP_BACKUP_FILE" ]; then
    rm -f "$TEMP_BACKUP_FILE"
    log "ERROR: Backup file is empty or does not exist"
    exit 1
fi

# gzip 무결성 검증 통과 후 최종 파일명으로 원자적 교체(mv)
if ! gzip -t "$TEMP_BACKUP_FILE" 2>/dev/null; then
    rm -f "$TEMP_BACKUP_FILE"
    log "ERROR: Backup file integrity check failed"
    exit 1
fi
log "Backup file integrity verified"

mv -f "$TEMP_BACKUP_FILE" "$BACKUP_FILE"
TEMP_BACKUP_FILE=""
BACKUP_SIZE=$(du -h "$BACKUP_FILE" | cut -f1)
log "Backup completed successfully: $BACKUP_FILE ($BACKUP_SIZE)"

# 보관 주기가 지난 백업 파일 및 잔여 임시 파일 정리 (와일드카드 오매칭 방지)
log "Cleaning up backups older than $RETENTION_DAYS days..."
find "$BACKUP_DIR" -maxdepth 1 -type f -name ".${SAFE_DB_NAME}-*.sql.gz.tmp" -mtime +1 -delete 2>/dev/null || true
DELETED_COUNT=$(find "$BACKUP_DIR" -maxdepth 1 -type f -name "${SAFE_DB_NAME}-*.sql.gz" -mtime +"$RETENTION_DAYS" -print -delete | wc -l | tr -d ' ')
if [ "$DELETED_COUNT" -gt 0 ]; then
    log "Deleted $DELETED_COUNT old backup(s)"
else
    log "No old backups to delete"
fi

# 현재 보관 중인 백업 개수 집계 (공백·글로빙 분절 및 ls 종료 코드 영향 방지)
BACKUP_COUNT=$(find "$BACKUP_DIR" -maxdepth 1 -type f -name "${SAFE_DB_NAME}-*.sql.gz" | wc -l | tr -d ' ')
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
