"""job 이벤트 CDC 커넥터(``zm-job-events``)를 kafka-connect 에 등록한다.

**휴면 (2026-09-21).** 2026-09-18 설계 변경으로 outbox 가 폐기되어 캡처 대상 테이블
``job_event_outbox`` 가 없어졌다. 2026-09-21 이름 전면 변경에서 커넥터는
``mig-job-events``/``mig.job.events``/``schema-changes.mig_manager`` 로 가기로 했으나,
템플릿은 ``CDC_OUTBOX.md`` §4.2 블록과 **바이트가 같아야** 해서(``--check-doc``) 그 문서가
갱신될 때 템플릿·파일 이름·아래 ``CONNECTOR_NAME``·``ZM_CDC_SERVER_ID`` 자리표시자·
``scripts/stack.sh`` 의 ``CDC_CONNECTOR`` 를 함께 바꾼다. 아래 이름들은 그때까지 옛 값이다.

compose 의 one-shot 서비스 ``cdc-init`` 이 실행한다(``python3 /cdc/register_connector.py``).
표준 라이브러리만 쓴다.

출처
  - 커넥터 JSON: 커넥터 설계의
    ``<!-- cdc-connector-json:begin/end -->`` 사이 코드 블록을 바이트 그대로 복사한
    ``zm-job-events-connector.json``. 문서가 바뀌면 ``--check-doc`` 으로 차이를 확인하고 다시 복사한다.
  - 자리표시자 치환 규칙: ``mq/new_agent/mq_server/mig_mq_server/tests/test_cdc_debezium.py`` 의
    ``_connector_json`` (``${이름}`` 을 값으로 바꾸고, ``${routedByValue}`` 만 Debezium 이 치환하도록 남긴다).
    (그 테스트는 2026-09-18 설계 변경으로 폐기됐다 — 규칙만 여기에 남는다.)
  - 문서의 자리표시자 이름은 바뀔 수 있다. 그래서 **템플릿에 실제로 있는 자리표시자만** 치환하고,
    그 자리표시자에 대응하는 환경 변수만 필수로 검사한다. 아래 표에 없는 자리표시자가 템플릿에
    생기면 설정 오류(exit 2)로 멈추므로 ``PLACEHOLDER_ENV`` 에 추가한다.

이름 (설치마다 붙이던 접미사는 없다)
  - 커넥터 이름: ``zm-job-events`` (템플릿의 ``name``. 고정값, 자리표시자가 아니다)
  - 이벤트 토픽: ``zm.job.events`` / 스키마 이력 토픽: ``schema-changes.zconverter_mq_manager``
  - 관리 VM 마다 브로커가 따로이므로 구분자를 두지 않는다. 예전 ``CDC_SUFFIX`` 는 쓰지 않으며,
    환경에 남아 있으면 무시하고 경고만 남긴다.

환경 변수
  ==================  ===========================  ===============================================
  변수                기본값                       용도 (템플릿 자리표시자)
  ==================  ===========================  ===============================================
  CONNECT_URL         http://kafka-connect:8083    Kafka Connect REST 주소
  CDC_SERVER_ID       (정수)                       ``${ZM_CDC_SERVER_ID}`` binlog replica id (db server_id 와 달라야 함)
  CDC_DB_USER         -                            ``${CDC_USER}``
  CDC_DB_PASSWORD     -                            ``${CDC_PW}`` (어떤 출력에도 찍지 않는다)
  CDC_DB_HOST         db                           ``${DB_HOST}``
  CDC_DB_PORT         3306                         ``${DB_PORT}``
  CDC_BOOTSTRAP       kafka:9092                   ``${KAFKA_BOOTSTRAP}`` (예전 이름 ``${BOOTSTRAP}``) 스키마 이력 저장 브로커
  CDC_AGENT_ID        -                            ``${AGENT_ID}`` (예전 문서의 topic.prefix. 현재 템플릿에는 없음)
  ==================  ===========================  ===============================================

  기본값이 ``-`` 인 변수는 템플릿이 그 자리표시자를 쓸 때만 필수다.
  ``CDC_SUFFIX`` 는 더 이상 쓰지 않는다 (OBSOLETE_ENV).

옵션
  --template PATH     템플릿 경로 (기본: 스크립트 옆 zm-job-events-connector.json, 컨테이너에서는 /cdc/...)
  --render            네트워크 없이 치환 결과를 출력 (비밀번호 마스킹)
  --check-doc PATH    CDC_OUTBOX.md 의 블록과 템플릿이 바이트 단위로 같은지 확인 (다르면 exit 1)

동작
  1. ``GET /connectors`` 가 200 을 줄 때까지 대기 (최대 240초)
  2. ``PUT /connectors/<name>/config`` 로 config 만 전송 (201 생성 / 200 갱신. 같은 명령으로 재등록 가능)
  3. ``/connectors/<name>/status`` 에서 connector·tasks 가 모두 RUNNING 이면 exit 0 (최대 180초),
     FAILED 면 trace 출력 후 exit 1. RUNNING 은 초기 스냅샷 완료를 뜻하지 않는다.

종료 코드: 0 성공, 1 등록·상태 실패 / 문서 불일치, 2 설정 오류
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request

# 스크립트와 같은 디렉토리의 템플릿 (컨테이너에서는 /cdc/zm-job-events-connector.json)
DEFAULT_TEMPLATE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "zm-job-events-connector.json")
# test_cdc_debezium.py::_connector_json 과 같은 추출 정규식
DOC_BLOCK_RE = re.compile(r"<!-- cdc-connector-json:begin -->\s*```json\n(.*?)```\s*<!-- cdc-connector-json:end -->",
                          re.S)
PLACEHOLDER_RE = re.compile(r"\$\{(\w+)\}")
DEBEZIUM_PLACEHOLDERS = {"routedByValue"}          # Debezium 이 치환하는 리터럴
CONNECTOR_NAME = "zm-job-events"                   # 템플릿 name 의 기대값 (접미사 없음)
MASK = "********"

CONNECT_WAIT_SEC = 240
STATUS_WAIT_SEC = 180
PUT_RETRY_SEC = 60

EXIT_OK, EXIT_FAIL, EXIT_CONFIG = 0, 1, 2

# 템플릿 자리표시자 <- (환경 변수, 기본값). 기본값 None 은 템플릿이 쓸 때 필수
PLACEHOLDER_ENV = {
    "DB_HOST": ("CDC_DB_HOST", "db"),
    "DB_PORT": ("CDC_DB_PORT", "3306"),
    "CDC_USER": ("CDC_DB_USER", None),
    "CDC_PW": ("CDC_DB_PASSWORD", None),
    "ZM_CDC_SERVER_ID": ("CDC_SERVER_ID", None),
    "KAFKA_BOOTSTRAP": ("CDC_BOOTSTRAP", "kafka:9092"),
    "BOOTSTRAP": ("CDC_BOOTSTRAP", "kafka:9092"),     # 2026-09-17 05:35 이전 문서의 이름
    "AGENT_ID": ("CDC_AGENT_ID", None),               # 2026-09-17 05:35 이전 문서의 topic.prefix
}
# 더 이상 쓰지 않는 환경 변수 (예전 .env 에 남아 있으면 무시하고 경고만 한다)
OBSOLETE_ENV = {
    "CDC_SUFFIX": "커넥터 이름·토픽에 접미사를 붙이지 않는다",
}
# 값 형식 검사 (자리표시자가 템플릿에 있을 때만)
VALIDATORS = {
    "ZM_CDC_SERVER_ID": (lambda v: v.isdigit() and int(v) > 0, "CDC_SERVER_ID 는 양의 정수여야 한다"),
    "DB_PORT": (lambda v: v.isdigit(), "CDC_DB_PORT 는 정수여야 한다"),
}
SECRET_ENV = "CDC_DB_PASSWORD"


class ConfigError(Exception):
    pass


def log(msg: str) -> None:
    # 진행 로그는 stderr (--render 의 stdout 은 JSON 만 남긴다)
    print(f"[cdc-init] {msg}", file=sys.stderr, flush=True)


class Redactor:
    """비밀번호(원문과 JSON 이스케이프 형태)를 출력 문자열에서 지운다."""

    def __init__(self, secret: str | None):
        self.forms = sorted({f for f in (secret, json.dumps(secret)[1:-1]) if f}, key=len, reverse=True) \
            if secret else []

    def __call__(self, text: str) -> str:
        for form in self.forms:
            text = text.replace(form, MASK)
        return text


def load_values(template: str, environ) -> dict[str, str]:
    """템플릿이 쓰는 자리표시자의 값만 환경 변수에서 읽는다."""
    used = set(PLACEHOLDER_RE.findall(template)) - DEBEZIUM_PLACEHOLDERS
    unknown = used - set(PLACEHOLDER_ENV)
    if unknown:
        raise ConfigError("대응하는 환경 변수가 정해지지 않은 자리표시자: " + ", ".join(sorted(unknown)))
    values, missing, problems = {}, [], []
    for placeholder in sorted(used):
        env_name, default = PLACEHOLDER_ENV[placeholder]
        value = environ.get(env_name, "")
        if env_name != SECRET_ENV:                  # 비밀번호는 공백도 값으로 취급
            value = value.strip()
        value = value or default
        if not value:
            missing.append(env_name)
            continue
        check = VALIDATORS.get(placeholder)
        if check and not check[0](value):
            problems.append(check[1])
        values[placeholder] = value
    if missing:
        problems.insert(0, "필수 환경 변수 없음: " + ", ".join(sorted(set(missing))))
    if problems:
        raise ConfigError("; ".join(problems))
    unused = sorted({env for ph, (env, _) in PLACEHOLDER_ENV.items() if ph not in used and environ.get(env)}
                    - {PLACEHOLDER_ENV[ph][0] for ph in used})
    if unused:
        log("참고: 템플릿이 쓰지 않아 무시한 환경 변수: " + ", ".join(unused))
    for env_name, why in sorted(OBSOLETE_ENV.items()):
        if environ.get(env_name):
            log(f"경고: {env_name} 은 더 이상 쓰지 않는다 — 무시함 ({why})")
    return values


def render(template: str, values: dict[str, str]) -> dict:
    """``${이름}`` 을 한 번에 치환한다.

    자리표시자는 모두 JSON 문자열 안에 있으므로 값을 JSON 이스케이프해서 넣는다(비밀번호에 ``"`` 나
    ``\\`` 가 있어도 JSON 이 깨지지 않는다). 한 번의 ``re.sub`` 이므로 값 안의 ``${...}`` 는 다시
    치환되지 않는다. 템플릿에 없는 자리표시자 값은 무시하고, 값이 없는 자리표시자는 오류다.
    """
    unknown = set(PLACEHOLDER_RE.findall(template)) - set(values) - DEBEZIUM_PLACEHOLDERS
    if unknown:
        raise ConfigError("값이 없는 자리표시자: " + ", ".join(sorted(unknown)))

    def sub(m: re.Match) -> str:
        name = m.group(1)
        if name in DEBEZIUM_PLACEHOLDERS:
            return m.group(0)
        return json.dumps(values[name])[1:-1]

    doc = json.loads(PLACEHOLDER_RE.sub(sub, template))
    if not isinstance(doc, dict) or not isinstance(doc.get("name"), str) or not isinstance(doc.get("config"), dict):
        raise ConfigError("템플릿 형식이 {name, config} 가 아니다")
    if doc["name"] != CONNECTOR_NAME:
        # 이름이 바뀌면 오프셋을 잃은 새 커넥터가 된다. 문서(§4.1·§4.2)가 바뀐 것이라면
        # CONNECTOR_NAME 과 compose 주석을 함께 고친다.
        log(f"경고: 템플릿의 커넥터 이름이 '{doc['name']}' 이다 (기대값 '{CONNECTOR_NAME}')")
    return doc


def masked(doc: dict, redact: Redactor) -> str:
    shown = json.loads(json.dumps(doc))
    if "database.password" in shown["config"]:
        shown["config"]["database.password"] = MASK
    return redact(json.dumps(shown, indent=2, ensure_ascii=False))


def http(method: str, url: str, body: dict | None = None, timeout: float = 10) -> tuple[int, object]:
    data = json.dumps(body).encode("utf-8") if body is not None else None
    req = urllib.request.Request(url, data=data, method=method,
                                 headers={"Content-Type": "application/json", "Accept": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            status, raw = resp.status, resp.read()
    except urllib.error.HTTPError as exc:
        status, raw = exc.code, exc.read()
    try:
        parsed = json.loads(raw) if raw else None
    except ValueError:
        parsed = raw.decode("utf-8", "replace")
    return status, parsed


def wait_connect(base: str) -> bool:
    log(f"kafka-connect 대기: GET {base}/connectors (최대 {CONNECT_WAIT_SEC}초)")
    deadline = time.monotonic() + CONNECT_WAIT_SEC
    last = ""
    while time.monotonic() < deadline:
        try:
            status, _ = http("GET", f"{base}/connectors", timeout=5)
            if status == 200:
                return True
            last = f"HTTP {status}"
        except OSError as exc:                      # URLError 는 OSError 의 하위 클래스
            last = exc.__class__.__name__
        time.sleep(3)
    log(f"kafka-connect 응답 없음 (마지막: {last})")
    return False


def put_config(base: str, name: str, config: dict, redact: Redactor) -> bool:
    deadline = time.monotonic() + PUT_RETRY_SEC
    while True:
        try:
            status, body = http("PUT", f"{base}/connectors/{name}/config", config, timeout=30)
        except OSError as exc:
            status, body = 0, exc.__class__.__name__
        if status in (200, 201):
            log(f"커넥터 {'생성' if status == 201 else '설정 갱신'} (HTTP {status})")
            return True
        # 409: 워커 리밸런스 중, 0/5xx: 일시 오류 -> 재시도
        if (status in (0, 409) or status >= 500) and time.monotonic() < deadline:
            log(f"PUT 재시도 (HTTP {status})")
            time.sleep(5)
            continue
        log(f"커넥터 등록 실패 (HTTP {status}): {redact(json.dumps(body, ensure_ascii=False))}")
        return False


def wait_running(base: str, name: str, redact: Redactor) -> bool:
    deadline = time.monotonic() + STATUS_WAIT_SEC
    last = None
    while time.monotonic() < deadline:
        try:
            status, st = http("GET", f"{base}/connectors/{name}/status", timeout=10)
        except OSError:
            status, st = 0, None
        if status == 200 and isinstance(st, dict):
            connector = st.get("connector") or {}
            tasks = st.get("tasks") or []
            states = [t.get("state") for t in tasks]
            failed = [x for x in (connector, *tasks) if x.get("state") == "FAILED"]
            if failed:
                log(f"FAILED: connector={connector.get('state')} tasks={states}")
                for item in failed:
                    log("trace:\n" + redact(str(item.get("trace", "(trace 없음)"))))
                return False
            if connector.get("state") == "RUNNING" and tasks and all(s == "RUNNING" for s in states):
                log(f"connector·tasks 모두 RUNNING (tasks={len(tasks)})")
                log("주의: RUNNING 은 초기 스냅샷 완료를 뜻하지 않는다. 이벤트 전달은 토픽 레코드나 "
                    "kafka-connect 로그의 'Connected to binlog' 로 확인한다")
                return True
            key = (connector.get("state"), tuple(states))
            if key != last:
                log(f"상태 대기: connector={key[0]} tasks={states}")
                last = key
        time.sleep(3)
    log(f"{STATUS_WAIT_SEC}초 안에 RUNNING 이 되지 않음")
    return False


def check_doc(doc_path: str, template_path: str) -> int:
    with open(doc_path, "r", encoding="utf-8") as fh:
        m = DOC_BLOCK_RE.search(fh.read())
    if not m:
        log(f"{doc_path} 에서 cdc-connector-json 블록을 찾지 못함")
        return EXIT_FAIL
    with open(template_path, "rb") as fh:
        current = fh.read()
    if m.group(1).encode("utf-8") == current:
        log(f"일치: {template_path} == {doc_path} §4.2")
        return EXIT_OK
    log(f"불일치: {template_path} 를 {doc_path} §4.2 블록으로 다시 복사해야 한다")
    return EXIT_FAIL


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="job 이벤트 CDC 커넥터 등록")
    parser.add_argument("--template", default=DEFAULT_TEMPLATE)
    parser.add_argument("--render", action="store_true", help="네트워크 없이 치환 결과 출력 (비밀번호 마스킹)")
    parser.add_argument("--check-doc", metavar="CDC_OUTBOX_MD", help="문서 블록과 템플릿 비교")
    args = parser.parse_args(argv)

    if args.check_doc:
        return check_doc(args.check_doc, args.template)

    redact = Redactor(os.environ.get(SECRET_ENV))
    try:
        with open(args.template, "r", encoding="utf-8") as fh:
            template = fh.read()
        doc = render(template, load_values(template, os.environ))
    except (ConfigError, OSError, ValueError) as exc:
        log(f"설정 오류: {redact(str(exc))}")
        return EXIT_CONFIG

    if args.render:
        print(masked(doc, redact))
        return EXIT_OK

    name, cfg = doc["name"], doc["config"]
    base = (os.environ.get("CONNECT_URL") or "http://kafka-connect:8083").rstrip("/")
    log(f"커넥터 {name} (db={cfg.get('database.hostname')}:{cfg.get('database.port')} "
        f"user={cfg.get('database.user')} server.id={cfg.get('database.server.id')} "
        f"topic.prefix={cfg.get('topic.prefix')})")
    if not wait_connect(base) or not put_config(base, name, cfg, redact):
        return EXIT_FAIL
    return EXIT_OK if wait_running(base, name, redact) else EXIT_FAIL


if __name__ == "__main__":
    sys.exit(main())
