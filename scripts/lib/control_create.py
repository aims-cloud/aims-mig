"""`control.sh` 의 신규 마이그레이션 화면이 쓰는 실행기.

**요청 본문을 여기서 만들지 않는다 — `test/migrate_full.sh` 를 부른다.** 이유가 셋이다.

  ① `POST /migrations` 의 본문은 **rest-api 소유의 계약**이다. 본문을 만드는 코드를 두 곳에
     두면 스키마가 바뀔 때 한쪽이 조용히 틀린다 — 이 저장소에서 오늘 하루에 그 모양을
     셋 봤다(`needs_cleanup` · `sCreatedBy` · `reached`).
  ② 그 본문은 손으로 적을 것이 아니다. **원본 VM 의 파티션 구성을 읽어** `backup[]` ·
     `recovery[]` 를 만들어야 하고, `recovery_device` 를 잘못 적는 것이 이 요청에서 가장
     흔하고 가장 늦게 드러나는 실수다(그 스크립트 머리말에 그렇게 적혀 있다).
  ③ 그 스크립트에 이미 `--source` · `--image` · `--network` · `--job` · `--dry-run` ·
     `--no-watch` 가 있다. 우리가 필요한 것이 전부 거기 있다.

**그래서 `control.sh` 는 `test/migrate_full.sh` 의 그 옵션들에 의존한다.**
저 옵션 이름이 바뀌면 이 화면이 깨진다.

**자식에게 fd 0 을 주지 않는다(`stdin=DEVNULL`).** 이 화면이 터미널을 쥐고 있는데 자식이
터미널을 읽으면 **사용자의 키를 조용히 가로챈다** — 같은 날 `test/migrate_full.sh:406` 에서
확인한 것과 같은 자리다(작업 제어가 꺼져 있으면 `SIGTTIN` 으로 멈추지도 않는다).

**자식의 출력은 파이프가 아니라 파일로 받는다.** 파이프로 받으면 이 화면이 먼저 끝났을 때
자식이 `EPIPE` 로 죽는다 — 요청은 1분 넘게 돌고 그 사이에 화면을 닫을 수 있으므로,
**화면이 죽어도 요청은 끝까지 가야 한다.**
"""

import os
import re
import subprocess
import tempfile
import threading

# `✓ migration 66 — 바로 따라갑니다` 만 잡는다. 같은 출력에 「migration 번호가 생기는 대로」
# 처럼 숫자가 아닌 줄이 있으므로 **느슨하게 찾지 않는다.**
_MIG_OK = re.compile(r"✓\s*migration\s+(\d+)")

# 작업 이름은 argv 로도 가고 `out/<이름>` 경로로도 쓰인다. 목록으로 넘기니 쉘 주입은
# 애초에 없지만, **경로가 되는 값**이라 글자를 제한한다.
JOB_OK = re.compile(r"^[A-Za-z0-9._-]{1,40}$")


def job_error(job):
    """작업 이름이 쓸 수 없으면 이유를, 쓸 수 있으면 `None`."""
    if not job:
        return "작업 이름이 비었습니다."
    if not JOB_OK.match(job):
        return "작업 이름은 영문·숫자·`.`·`_`·`-` 로 1~40자여야 합니다 (경로로도 쓰입니다)."
    return None


class Run:
    """`test/migrate_full.sh` 자식 하나.

    줄은 **파일에서 읽어 모은다.** `done` 이 되면 `rc` 가 채워진다. `mig` 는 보내는
    실행에서만 생긴다(미리보기는 아무것도 만들지 않으므로 `None` 이다).
    """

    def __init__(self, root, args, label, want_mig=False, script="migrate_full.sh"):
        self.root = root
        self.args = list(args)
        self.label = label
        # 부를 스크립트. 기본은 요청을 내는 쪽이고, 기록 수집은 `collect_logs.sh` 다.
        # **둘을 한 클래스로 두는 이유는 성질이 같기 때문이다** — `test/` 안에서 돌고,
        # fd 0 을 받으면 안 되고, 출력을 파일로 받아야 하고(화면이 먼저 닫혀도 끝까지
        # 가야 한다), 끝난 뒤 종료 코드를 봐야 한다.
        self.script = script
        # **보내는 실행만 번호를 찾는다.** 미리보기는 아무것도 만들지 않으므로 번호가
        # 있을 수 없다 — 2026-10-13 에 이 자리가 실제로 틀렸다. 받침(`out/.last`)을
        # 조건 없이 읽어 **지난 실행의 번호(62)를 미리보기의 결과로 들고 왔다.** 이
        # 파일의 머리말이 경고한 바로 그 모양을 코드가 하고 있었다.
        self.want_mig = want_mig
        self.lock = threading.Lock()
        self._lines = []
        self.rc = None
        self.mig = None
        self.err = None
        self.path = None
        self._p = None
        self._fh = None

    # ── 시작·정리
    def start(self):
        test_dir = os.path.join(self.root, "test")
        script = os.path.join(test_dir, self.script)
        if not os.access(script, os.X_OK):
            self.err = "test/%s 를 실행할 수 없습니다: %s" % (self.script, script)
            self.rc = -1
            return False
        try:
            fd, self.path = tempfile.mkstemp(prefix="control-%s-" % self.label, suffix=".log")
            self._fh = os.fdopen(fd, "w")
            self._p = subprocess.Popen(
                ["bash", script] + self.args,
                cwd=test_dir,
                stdin=subprocess.DEVNULL,          # 머리말 참조 — 키를 가로채지 않게
                stdout=self._fh, stderr=subprocess.STDOUT,
                close_fds=True,
            )
        except Exception as exc:
            self.err = str(exc)
            self.rc = -1
            return False
        threading.Thread(target=self._pump, daemon=True).start()
        return True

    def _pump(self):
        """로그 파일을 따라 읽는다. **자식이 끝난 뒤에도 한 번 더 읽는다** — 마지막 줄이
        끝나는 순간에 쓰이면 놓친다."""
        # **지역으로 받아 둔다** — `self._p`·`self.path` 는 `start()` 가 채우므로 형식
        # 검사기에 `None` 일 수 있다. `start()` 가 성공한 뒤에만 이 thread 가 돈다.
        proc, path, fh = self._p, self.path, self._fh
        if proc is None or path is None:
            self.rc = -1
            return
        seen = 0
        while True:
            alive = (proc.poll() is None)
            try:
                with open(path, "r", errors="replace") as f:
                    f.seek(seen)
                    chunk = f.read()
                    seen = f.tell()
            except OSError:
                chunk = ""
            if chunk:
                with self.lock:
                    for line in chunk.splitlines():
                        self._lines.append(line.rstrip())
                        m = _MIG_OK.search(line)
                        if m:
                            self.mig = int(m.group(1))
            if not alive:
                if not chunk:                      # 끝났고 더 읽을 것도 없다
                    break
                continue
            threading.Event().wait(0.3)
        self.rc = proc.returncode
        try:
            if fh is not None:
                fh.close()
        except Exception:
            pass
        # 받침은 **보내는 실행이 성공했는데 출력에서 번호를 못 봤을 때만** 쓴다.
        # 거부(rc=4)된 실행에 받침을 쓰면 `.last` 의 지난 번호를 결과로 읽는다.
        if self.want_mig and self.mig is None and self.rc == 0:
            self.mig = _last_from_out(self.root)

    @property
    def done(self):
        return self.rc is not None

    def lines(self):
        with self.lock:
            return list(self._lines)

    def tail(self, n):
        with self.lock:
            return self._lines[-n:] if n > 0 else []


def _last_from_out(root):
    """`✓ migration N` 을 못 봤을 때의 **받침**. `test/out/.last` 가 그 번호를 들고 있다.

    **이것을 1차 수단으로 쓰지 않는 이유** — 그 파일은 지난 실행의 번호일 수도 있다.
    자기 실행의 출력에서 본 번호가 아니면 **남의 번호를 자기 것으로 읽는** 자리가 된다.
    그래서 출력에서 못 본 경우에만, 받침으로만 쓴다.
    """
    try:
        with open(os.path.join(root, "test", "out", ".last")) as f:
            v = f.read().strip()
        return int(v) if v.isdigit() else None
    except (OSError, ValueError):
        return None


def preview(root, vm, job):
    """`--dry-run` — **아무것도 보내지 않는다.** 보낼 내용을 사람이 읽을 꼴로 찍어 준다."""
    r = Run(root, ["--dry-run", "--source", vm, "--job", job], "preview")
    r.start()
    return r


def send(root, vm, job):
    """`--no-watch` — 요청을 보내고 번호만 받아 끝낸다. 감시는 이 화면이 한다."""
    r = Run(root, ["--no-watch", "--source", vm, "--job", job], "create", want_mig=True)
    r.start()
    return r


# 수집 결과 줄에서 저장 위치를 집어낸다. `collect_logs.sh` 의 마지막 줄이 이 꼴이다.
_WHERE = re.compile(r"모았습니다:\s*(\S+)")


def collect(root, mig):
    """끝난 마이그레이션의 기록을 모은다 — `test/collect_logs.sh <번호>`.

    **왜 이 화면이 부르나** — `test/migrate_full.sh` 는 **감시를 할 때만** 끝에서 이것을
    부른다(그쪽 기본이 자동이고 `--no-logs` 로 끈다). 그런데 이 화면은 요청을
    `--no-watch` 로 보내고 감시를 자기가 하므로 **그 자동 수집이 돌 자리가 없다.**
    그래서 감시하는 쪽이 모은다.

    **모으는 것이 왜 중요한가** — 그 기록의 원본 셋이 전부 사라진다(`collect_logs.sh`
    머리말): DB 진행 로그 7일 · VM 의 stdout 7일 · 컨테이너 로그는 **재생성 즉시**.
    """
    r = Run(root, [str(int(mig))], "logs", script="collect_logs.sh")
    r.start()
    return r


def where(run):
    """수집기가 적어 둔 저장 위치. 못 찾으면 `None` — **꾸며서 적지 않는다.**"""
    for line in run.lines():
        m = _WHERE.search(line)
        if m:
            return m.group(1)
    return None


def suggest_job(now):
    """`migrate_full.sh` 가 쓰는 꼴과 같게 제안한다 — `testMMDDHHMM`."""
    return "test" + now.strftime("%m%d%H%M")
