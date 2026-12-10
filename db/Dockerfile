# 운영 배포용 이미지 (개발 환경은 compose.yaml 에서 공식 이미지 + bind mount 사용)

# DB 서버: 스키마(10-, 20-)와 계정 생성 스크립트(90-), CDC 용 binlog 설정(conf.d) 포함
FROM mariadb:11 AS server
COPY init/ /docker-entrypoint-initdb.d/
COPY conf.d/ /etc/mysql/conf.d/
