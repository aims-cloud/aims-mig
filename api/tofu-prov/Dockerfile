# tofu-prov — 프로비저닝 실행 컨테이너.
#
# rest-api 가 요청 1건마다 이 이미지로 컨테이너 1개를 띄운다. 이름은 rest-api 가 정한다
# (prov-<요청 8자리>-<순번 2자리>).
#
# mig-mq-server 를 베이스로 쓰지 않는다. 공유하던 코드가 사라졌고 —
# 내부 API 클라이언트도, runner 도, DB 도 쓰지 않는다 — 남은 것은 표준 라이브러리로만 도는
# prov 패키지와 OpenTofu CLI 뿐이라, MQ 서버 이미지를 얹으면 쓰지 않는 의존성(FastAPI·
# cryptography·PyMySQL)까지 따라온다. python:3.12-slim 위에 직접 올린다.
#
# 빌드 컨텍스트: api/tofu-prov/  +  named context `tofu-dist` (OpenTofu zip 이 있는 디렉토리)
#   scripts/build_image.sh 가 zip 을 호스트에서 받아 sha256 을 확인한 뒤 넘긴다.
#   빌드 중에 인터넷을 쓰지 않으므로 폐쇄망 빌드 호스트에서도 그대로 된다
#   (미리 받아둔 zip 을 `--tofu-zip <file>` 로 지정).
#
#   scripts/build_image.sh
#   또는 직접:
#     docker build -t tofu-prov:2.0.0-b0 \
#       --build-arg TOFU_VERSION=1.12.6 \
#       --build-arg TOFU_SHA256=5dc43d... \
#       --build-context tofu-dist=/path/to/dir .

ARG PYTHON_IMAGE=python:3.12-slim

# --- 1) zip 검증·해제 (파이썬의 zipfile 을 쓴다. unzip 을 설치하지 않는다) ---
FROM ${PYTHON_IMAGE} AS tofu
ARG TOFU_VERSION=1.12.6
ARG TOFU_SHA256=5dc43da4f750f33873dc25e94587128709e819e544b7be9016b255316153c3a8
COPY --from=tofu-dist tofu_${TOFU_VERSION}_linux_amd64.zip /tmp/tofu.zip
RUN python -c "import hashlib,os,shutil,sys,zipfile; \
want=sys.argv[1].lower(); \
got=hashlib.sha256(open('/tmp/tofu.zip','rb').read()).hexdigest(); \
sys.exit('tofu zip sha256 mismatch: expected %s, got %s' % (want, got)) if got != want else None; \
os.makedirs('/out', exist_ok=True); \
zf=zipfile.ZipFile('/tmp/tofu.zip'); \
shutil.copyfileobj(zf.open('tofu'), open('/out/tofu','wb')); \
os.chmod('/out/tofu', 0o755)" "$TOFU_SHA256"

# --- 2) 최종 이미지 ---
FROM ${PYTHON_IMAGE}
ARG TOFU_VERSION=1.12.6
ARG MIG_UID=10001
ARG MIG_GID=10001

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PYTHONPATH=/opt/mig

# 비루트 사용자. uid/gid 를 고정해 두면 rest-api 가 마운트할 /state 디렉토리의 소유자를
# 맞추기 쉽다(호스트에서 chown 10001:10001 <state dir>).
RUN groupadd --gid "${MIG_GID}" mig \
 && useradd --uid "${MIG_UID}" --gid "${MIG_GID}" --home-dir /opt/mig --shell /usr/sbin/nologin \
            --no-create-home mig

COPY --from=tofu /out/tofu /usr/local/bin/tofu
COPY tofu.rc /etc/mig/tofu.rc
COPY prov/ /opt/mig/prov/

# .tf 템플릿과 .terraform.lock.hcl 은 이미지에 굽는다.
# provider 플러그인만 이미지 밖이다: 호스트 디렉토리를 /opt/mig/tofu/plugins 에
# 읽기 전용으로 마운트한다(§5.8). 이미지 안의 lock 이 그 디렉토리의 무결성을 지키므로
# 현장에서 lock 과 provider 를 함께 바꿀 수 없다.
COPY tofu/ /opt/mig/tofu/templates/

# 굽는 시점에 계약을 확인한다. 템플릿이 하나라도 깨져 있으면 기동 preflight 가 아니라
# 빌드가 실패해야 한다(현장에 나간 뒤에 알게 되는 것이 가장 비싸다).
RUN mkdir -p /opt/mig/tofu/plugins /state \
 && chown "${MIG_UID}:${MIG_GID}" /state \
 && chmod 0700 /state \
 && chmod 0644 /etc/mig/tofu.rc \
 && chmod -R a-w,a+rX /opt/mig/tofu/templates /opt/mig/prov \
 && python -c "\
import json, sys; \
from pathlib import Path; \
root = Path('/opt/mig/tofu/templates'); \
dirs = sorted(d for d in root.iterdir() if d.is_dir()); \
sys.exit('no OpenTofu templates were copied into the image') if not dirs else None; \
problems = []; \
[problems.append(f'{d.name}: template.json is missing') for d in dirs if not (d / 'template.json').is_file()]; \
tpls = {d.name: json.loads((d / 'template.json').read_text()) for d in dirs if (d / 'template.json').is_file()}; \
[problems.append(f'{n}: schema must be 1') for n, t in tpls.items() if t.get('schema') != 1]; \
[problems.append(f'{n}: .terraform.lock.hcl is missing (scripts/tofu_lock.sh)') \
 for n, t in tpls.items() if t.get('providers') and not (root / n / '.terraform.lock.hcl').is_file()]; \
sys.exit('; '.join(problems)) if problems else print('templates:', ', '.join(sorted(tpls)))" \
 && python -c "import prov.run, prov.preflight, prov.cloud; print('prov ok')" \
 && tofu version

ENV TF_CLI_CONFIG_FILE=/etc/mig/tofu.rc \
    MIG_TOFU_VERSION=${TOFU_VERSION} \
    MIG_TOFU_BIN=/usr/local/bin/tofu \
    MIG_TOFU_TEMPLATE_DIR=/opt/mig/tofu/templates \
    MIG_TOFU_PLUGIN_DIR=/opt/mig/tofu/plugins \
    MIG_STATE_DIR=/state

# 어떤 provider 조합을 전제로 구운 lock 인지 이미지에 남긴다. 값은 scripts/build_image.sh 가
# template.json 에서 뽑아 --build-arg 로 넣는다(예: "openstack=3.4.0").
ARG TF_PROVIDERS=""
ARG MIG_VERSION=unknown
ARG MIG_BUILD=unknown

LABEL org.opencontainers.image.title="tofu-prov" \
      org.opencontainers.image.description="One provisioning request, one container (OpenTofu)" \
      org.opencontainers.image.version="${MIG_VERSION}+b${MIG_BUILD}" \
      com.mig.tofu_version="${TOFU_VERSION}" \
      com.mig.tf_providers="${TF_PROVIDERS}"

WORKDIR /opt/mig
USER mig

# 인자는 VM 사양(--image/--flavor/...)이고, 배선은 전부 환경변수다(TOFU_PROV.md).
# `preflight` 하나만 예약어: 미러 점검만 하고 끝낸다.
ENTRYPOINT ["python", "-m", "prov"]
