#!/bin/bash
# 두 DB(rest-api / MQ 서버)를 통합 관리하는 계정, MQ 서버 역할별 계정, Debezium CDC 계정을 만든다.
#
# 실행 시점: DB 볼륨이 비어 있는 최초 1회. 이후 계정·비밀번호 변경은 root 로 직접 한다.
# 실행 순서: 10-, 20- 스키마가 DB 를 만든 뒤에 돌도록 90- 을 붙였다.
#            (GRANT 자체는 DB 가 없어도 통과하지만, 순서를 눈에 보이게 두는 편이 낫다)
#
# 계정 (2026-09-21 이름 전면 변경, RESTRUCTURE_PLAN_2026-09-21 §2.1·§3)
#   ${DB_USER}(=mig_api)   두 DB 에 ALL PRIVILEGES. api / mq 컨테이너와 MQ 서버의
#                          api·rest-api·cli 가 공용으로 쓴다 (옛 이름 manager)
#   mig_migrate            MQ DB 에 ALL PRIVILEGES — 마이그레이션은 DDL 이 필요하다
#   mig_worker             MQ DB 에 SELECT, INSERT, UPDATE, DELETE — sweeper
#   mig_readonly           MQ DB 에 SELECT — 사람이 조회할 때
#   ${CDC_DB_USER}(=mig_cdc)  전 DB binlog 읽기 (옛 이름 zm_cdc)
#
# 역할별 계정 3개는 **선택**이다. 환경 변수가 비어 있으면 그 계정을 만들지 않고, 해당
# 역할도 ${DB_USER} 를 그대로 쓴다(config.py 가 빈 MIG_*_DB_USER 를 미설정으로 본다).
#
# CDC 계정 권한은 ON *.* 이므로 전 DB 를 읽을 수 있다.
# kafka-connect 컨테이너만 이 계정을 쓴다.
#
# 이 파일은 실행 권한이 없어야 한다. mariadb 엔트리포인트가 실행 비트가 없는 .sh 를
# source 로 읽어 docker_process_sql 을 쓸 수 있게 해준다. 아래 fallback 은 그 외의 경우용.

set -euo pipefail

: "${DB_USER:?missing DB_USER}"
: "${DB_PASSWORD:?missing DB_PASSWORD}"
: "${API_DB_NAME:?missing API_DB_NAME}"
: "${MQ_DB_NAME:?missing MQ_DB_NAME}"
: "${CDC_DB_USER:?missing CDC_DB_USER}"
: "${CDC_DB_PASSWORD:?missing CDC_DB_PASSWORD}"

SQL="
CREATE USER IF NOT EXISTS '${DB_USER}'@'%' IDENTIFIED BY '${DB_PASSWORD}';
ALTER USER '${DB_USER}'@'%' IDENTIFIED BY '${DB_PASSWORD}';
GRANT ALL PRIVILEGES ON \`${API_DB_NAME}\`.* TO '${DB_USER}'@'%';
GRANT ALL PRIVILEGES ON \`${MQ_DB_NAME}\`.* TO '${DB_USER}'@'%';
CREATE USER IF NOT EXISTS '${CDC_DB_USER}'@'%' IDENTIFIED BY '${CDC_DB_PASSWORD}';
ALTER USER '${CDC_DB_USER}'@'%' IDENTIFIED BY '${CDC_DB_PASSWORD}';
GRANT SELECT, RELOAD, SHOW DATABASES, REPLICATION SLAVE, REPLICATION CLIENT ON *.* TO '${CDC_DB_USER}'@'%';
"

made_roles=""
skipped_roles=""

# add_role <user> <password> <권한 목록>  — MQ DB 한 곳에만 GRANT 한다
add_role() {
  local user=$1 pw=$2 privs=$3
  if [ -z "${user}" ] || [ -z "${pw}" ]; then
    skipped_roles="${skipped_roles} ${user:-(이름 없음)}"
    return 0
  fi
  SQL="${SQL}
CREATE USER IF NOT EXISTS '${user}'@'%' IDENTIFIED BY '${pw}';
ALTER USER '${user}'@'%' IDENTIFIED BY '${pw}';
GRANT ${privs} ON \`${MQ_DB_NAME}\`.* TO '${user}'@'%';
"
  made_roles="${made_roles} ${user}(${privs})"
}

# 권한 근거: mq/new_agent/mq_server/env.example [역할별 DB] 절
#   MIGRATE = python -m mig_mq_server.migrations.migrate (DDL 권한이 필요한 유일한 역할)
#   WORKER  = python -m mig_mq_server.workers sweeper (행 읽기·갱신·삭제)
add_role "${MIG_MIGRATE_DB_USER:-}"  "${MIG_MIGRATE_DB_PASSWORD:-}"  "ALL PRIVILEGES"
add_role "${MIG_WORKER_DB_USER:-}"   "${MIG_WORKER_DB_PASSWORD:-}"   "SELECT, INSERT, UPDATE, DELETE"
add_role "${MIG_READONLY_DB_USER:-}" "${MIG_READONLY_DB_PASSWORD:-}" "SELECT"

SQL="${SQL}
FLUSH PRIVILEGES;
"

if declare -F docker_process_sql >/dev/null 2>&1; then
  docker_process_sql --database=mysql <<<"${SQL}"
else
  mariadb --protocol=socket -uroot -p"${MARIADB_ROOT_PASSWORD:-}" mysql <<<"${SQL}"
fi

echo "[db] user '${DB_USER}' granted ALL PRIVILEGES on ${API_DB_NAME}, ${MQ_DB_NAME}"
if [ -n "${made_roles}" ]; then
  echo "[db] MQ 역할별 계정 on ${MQ_DB_NAME}:${made_roles}"
fi
if [ -n "${skipped_roles}" ]; then
  echo "[db] 건너뛴 역할별 계정 (환경 변수 비어 있음):${skipped_roles} — 해당 역할은 '${DB_USER}' 를 쓴다"
fi
echo "[db] user '${CDC_DB_USER}' granted SELECT, RELOAD, SHOW DATABASES, REPLICATION SLAVE, REPLICATION CLIENT on *.* (CDC)"
