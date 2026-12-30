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

BACKUP_DIR="${BACKUP_DIR%/}"
BACKUP_DIR="${BACKUP_DIR:-/}"
TEMP_BACKUP_FILE=""
BACKUP_FILE=""

# Logging function
log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $*"
}

# 종료 시 미완성 임시 백업 파일 자동 정리 (SIGKILL 제외, 잔여 파일은 다음 실행 시 정리)
cleanup() {
    if [ -n "${TEMP_BACKUP_FILE:-}" ] && [ -e "$TEMP_BACKUP_FILE" ]; then
        rm -f "$TEMP_BACKUP_FILE"
    fi
}
trap cleanup EXIT
trap 'log "ERROR: Script failed at line $LINENO"' ERR

# 원문 DB_NAME의 SHA-256 앞 16자리 해시 계산 (Alpine BusyBox 및 GNU sha256sum 호환)
compute_hash16() {
    local input="$1"
    local digest=""
    if command -v sha256sum >/dev/null 2>&1; then
        digest=$(printf '%s' "$input" | sha256sum)
        digest="${digest%% *}"
    elif command -v shasum >/dev/null 2>&1; then
        digest=$(printf '%s' "$input" | shasum -a 256)
        digest="${digest%% *}"
    elif command -v openssl >/dev/null 2>&1; then
        digest=$(printf '%s' "$input" | openssl dgst -sha256 -r)
        digest="${digest%% *}"
    else
        log "ERROR: sha256sum utility is required for DB name hashing" >&2
        exit 1
    fi
    printf '%s' "${digest:0:16}"
}

# 무손실·무충돌(단사) 파일명 접두사 생성:
# - 일반 DB명(^[A-Za-z0-9][A-Za-z0-9._-]*$, 길이<=120, '--h' 미포함): 원문 그대로 유지 (예: ai_afterschool)
# - 그 외 치환 필요 문자(+, 공백, 와일드카드, 선행 ./-/_ 등) 또는 '--h' 포함 시: 안전 스템 + '--h' + SHA-256 16자 부여
resolve_safe_db_name() {
    local raw="$1"
    local LC_ALL=C
    if [[ ${#raw} -le 120 && "$raw" != *$'\n'* && "$raw" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && "$raw" != *"--h"* ]]; then
        printf '%s' "$raw"
        return 0
    fi

    local sanitized="${raw//[^abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-]/_}"
    while [[ "$sanitized" == [.-]* ]]; do
        sanitized="_${sanitized#?}"
    done
    if [ -z "$sanitized" ]; then
        sanitized="database"
    fi
    sanitized="${sanitized:0:120}"

    local hash16
    hash16=$(compute_hash16 "$raw")
    printf '%s--h%s' "$sanitized" "$hash16"
}

if ! [[ "$RETENTION_DAYS" =~ ^[0-9]+$ ]]; then
    log "ERROR: Invalid RETENTION_DAYS value: $RETENTION_DAYS"
    exit 1
fi

SAFE_DB_NAME=$(resolve_safe_db_name "$DB_NAME")
DATE=$(date +%Y-%m-%d_%H-%M-%S)
TS_GLOB="[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]_[0-9][0-9]-[0-9][0-9]-[0-9][0-9]"
SEQ_GLOB="[0-9][0-9][0-9][0-9]"
PRIMARY_CANDIDATE="${BACKUP_DIR}/${SAFE_DB_NAME}-${DATE}.sql.gz"

log "Starting database backup: ${DB_NAME}@${DB_HOST}:${DB_PORT}"
log "Backup prefix: $SAFE_DB_NAME (primary target: $PRIMARY_CANDIDATE)"
log "Retention period: $RETENTION_DAYS days"

# Create backup directory if it doesn't exist
mkdir -p "$BACKUP_DIR"
log "Backup directory: $BACKUP_DIR"
TEMP_BACKUP_FILE=$(mktemp "${BACKUP_DIR}/.${SAFE_DB_NAME}-${DATE}.sql.gz.tmp.XXXXXX")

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

# gzip 무결성 검증 통과 후 기존 백업을 덮어쓰지 않고 원자적으로 최종 경로 발행
if ! gzip -t "$TEMP_BACKUP_FILE" 2>/dev/null; then
    rm -f "$TEMP_BACKUP_FILE"
    log "ERROR: Backup file integrity check failed"
    exit 1
fi
log "Backup file integrity verified"

SEQ=0
while [ "$SEQ" -le 9999 ]; do
    if [ "$SEQ" -eq 0 ]; then
        CANDIDATE="$PRIMARY_CANDIDATE"
    else
        SEQ_TAG=$(printf '%04d' "$SEQ")
        CANDIDATE="${BACKUP_DIR}/${SAFE_DB_NAME}-${DATE}.${SEQ_TAG}.sql.gz"
    fi

    if ln "$TEMP_BACKUP_FILE" "$CANDIDATE" 2>/dev/null; then
        BACKUP_FILE="$CANDIDATE"
        rm -f "$TEMP_BACKUP_FILE"
        TEMP_BACKUP_FILE=""
        break
    elif [ -e "$CANDIDATE" ] || [ -L "$CANDIDATE" ]; then
        # 동일 초에 이미 생성된 백업이 존재하면 덮어쓰지 않고 다음 순번(.0001~.9999) 부여
        SEQ=$((SEQ + 1))
        continue
    else
        # 하드링크 미지원 파일시스템 폴백: 기존 파일 덮어쓰기 금지(mv -n) 후 이동 성공 여부 확인
        mv -n "$TEMP_BACKUP_FILE" "$CANDIDATE"
        if [ ! -e "$TEMP_BACKUP_FILE" ] && [ -e "$CANDIDATE" ]; then
            BACKUP_FILE="$CANDIDATE"
            TEMP_BACKUP_FILE=""
            break
        elif [ -e "$CANDIDATE" ] || [ -L "$CANDIDATE" ]; then
            SEQ=$((SEQ + 1))
            continue
        else
            log "ERROR: Failed to publish backup file to $CANDIDATE"
            exit 1
        fi
    fi
done

if [ -z "$BACKUP_FILE" ]; then
    log "ERROR: Exhausted same-second collision slots for ${SAFE_DB_NAME}-${DATE}"
    exit 1
fi

BACKUP_SIZE=$(du -h "$BACKUP_FILE" | cut -f1)
log "Backup completed successfully: $BACKUP_FILE ($BACKUP_SIZE)"

# 보관 주기가 지난 해당 DB 백업 파일 및 잔여 임시 파일만 정확히 정리 (접두사·타임스탬프 경계 고정)
log "Cleaning up backups older than $RETENTION_DAYS days..."
find "$BACKUP_DIR" -maxdepth 1 -type f \
    -name ".${SAFE_DB_NAME}-${TS_GLOB}.sql.gz.tmp.??????" \
    -mtime +1 -delete 2>/dev/null || true
DELETED_COUNT=$(find "$BACKUP_DIR" -maxdepth 1 -type f \
    \( -name "${SAFE_DB_NAME}-${TS_GLOB}.sql.gz" -o -name "${SAFE_DB_NAME}-${TS_GLOB}.${SEQ_GLOB}.sql.gz" \) \
    -mtime +"$RETENTION_DAYS" -print -delete | wc -l | tr -d ' ')
if [ "$DELETED_COUNT" -gt 0 ]; then
    log "Deleted $DELETED_COUNT old backup(s)"
else
    log "No old backups to delete"
fi

# 현재 보관 중인 해당 DB 백업 개수만 집계 (타 DB 접두사 및 와일드카드 간섭 차단)
BACKUP_COUNT=$(find "$BACKUP_DIR" -maxdepth 1 -type f \
    \( -name "${SAFE_DB_NAME}-${TS_GLOB}.sql.gz" -o -name "${SAFE_DB_NAME}-${TS_GLOB}.${SEQ_GLOB}.sql.gz" \) \
    | wc -l | tr -d ' ')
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
