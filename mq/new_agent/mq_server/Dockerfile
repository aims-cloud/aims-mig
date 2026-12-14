# mig-mq-server — v2 서버 이미지 하나로 모든 역할을 돌린다 (결정 D3, REDESIGN_PLAN_v2 §6.4).
#
# 빌드 컨텍스트: mq_server/   (같은 디렉토리의 .dockerignore 가 허용 목록으로 걸러낸다)
#   docker build -f Dockerfile -t mig-mq-server:2.0.0-b0 \
#     --build-arg MIG_VERSION=2.0.0 --build-arg MIG_BUILD=0 --build-arg MIG_SRC_SHA256=<hex> .
#   실제 빌드는 scripts/build_image.sh 를 쓴다(버전·매니페스트·태그 자동).
#
# 담는 것: mig_mq_server 패키지 + 런타임 의존성 + 엔트리포인트.
# 담지 않는 것: mig_mq_server/tests, requirements-dev.txt(pytest·httpx), module_repository/,
#   resources/, v1 자산(api_server/, app/, docker/).
# OpenTofu 도, 프로비저닝 코드도 들어 있지 않다 — 그쪽은 별도 이미지 tofu-prov 다
# (트리는 api/tofu-prov/).
#
# 기본 CMD 는 없다. 역할은 compose 의 command 가 정한다(entrypoint.sh 의 역할 이름 참고).

FROM python:3.12-slim AS base

# slim 이미지에는 컴파일러가 없다. 의존성은 전부 manylinux 휠로 설치된다(cryptography 포함).

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

WORKDIR /app

# 1) 의존성 — 소스보다 먼저 설치해 레이어 캐시를 살린다
COPY mig_mq_server/requirements.txt /tmp/requirements.txt
RUN python -m pip install --no-cache-dir -r /tmp/requirements.txt && rm -f /tmp/requirements.txt

# 2) 비루트 사용자 — uid/gid 를 고정해 두면 compose 의 볼륨 소유자를 맞추기 쉽다.
ARG MIG_UID=10001
ARG MIG_GID=10001
RUN groupadd --gid "${MIG_GID}" mig \
 && useradd --uid "${MIG_UID}" --gid "${MIG_GID}" --home-dir /app --shell /usr/sbin/nologin --no-create-home mig

# 3) 소스와 실행 도구
COPY mig_mq_server/ /app/mig_mq_server/
COPY scripts/entrypoint.sh /usr/local/bin/mig-entrypoint
COPY scripts/healthcheck.py /usr/local/bin/mig-healthcheck
RUN chmod 0755 /usr/local/bin/mig-entrypoint /usr/local/bin/mig-healthcheck

# 4) 작업 디렉토리 하나만 만든다. 볼륨은 쓰지 않는다 — 첨부·모듈·로그가 전부 MQ 밖으로
#    나갔으므로 /var/lib/mig/{storage,modules,server-modules} 와 /var/log/mig 는 없앴다
RUN mkdir -p /work && chown "${MIG_UID}:${MIG_GID}" /work

# 5) 빌드 신원 — /health 가 그대로 돌려준다 (api/common.py, REDESIGN_PLAN_v2 §6.2)
ARG MIG_VERSION=unknown
ARG MIG_BUILD=unknown
ARG MIG_SRC_SHA256=unknown
ENV MIG_VERSION=${MIG_VERSION} \
    MIG_BUILD=${MIG_BUILD} \
    MIG_SRC_SHA256=${MIG_SRC_SHA256}

LABEL org.opencontainers.image.title="mig-mq-server" \
      org.opencontainers.image.description="MIG MQ server v2 (api / rest-api / sweeper / migrate / cli)" \
      org.opencontainers.image.version="${MIG_VERSION}+b${MIG_BUILD}" \
      com.mig.src_sha256="${MIG_SRC_SHA256}"

USER mig

ENTRYPOINT ["/usr/local/bin/mig-entrypoint"]
# CMD 없음: 역할(api / rest-api / sweeper / migrate / cli)은 compose 의 command 가
# 지정한다. 인자 없이 실행하면 entrypoint 가 역할 목록을 찍고 2 로 끝난다.
