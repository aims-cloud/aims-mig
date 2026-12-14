#!/usr/bin/env python3
"""healthcheck.py - GET /health 확인 (이미지 안에서는 ``mig-healthcheck``).

사용법::

    scripts/healthcheck.py                          # http://127.0.0.1:8000/health
    scripts/healthcheck.py http://127.0.0.1:54000   # /health 를 자동으로 붙인다
    scripts/healthcheck.py --quiet http://mig-mq-api:8000/health
    scripts/healthcheck.py --timeout 3 --retries 20 --interval 1 http://127.0.0.1:8000

여러 URL 을 주면 전부 200 이어야 성공이다(mig-mq-api + mig-mq-rest-api 동시 확인).

표준 라이브러리만 쓴다. python:3.12-slim 에는 curl 이 없어서 compose 의
``healthcheck`` 도 이 스크립트를 쓴다.

출력(성공, --quiet 아님)::

    ok http://127.0.0.1:8000/health version=2.0.0 build=0 src_sha256=<hex>

종료코드: 0 전부 정상, 1 확인 실패, 2 사용법 오류.
"""

from __future__ import annotations

import argparse
import json
import sys
import time
import urllib.error
import urllib.request

DEFAULT_URL = "http://127.0.0.1:8000/health"
EXIT_OK, EXIT_FAIL, EXIT_USAGE = 0, 1, 2


def normalize(url: str) -> str:
    if "://" not in url:
        url = "http://" + url
    return url if url.rstrip("/").endswith("/health") else url.rstrip("/") + "/health"


def probe(url: str, timeout: float) -> dict:
    req = urllib.request.Request(url, method="GET", headers={"User-Agent": "mig-healthcheck"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:  # noqa: S310 - http(s) only, operator supplied
        if resp.status != 200:
            raise RuntimeError(f"HTTP {resp.status}")
        body = resp.read(64 * 1024)
    try:
        data = json.loads(body)
    except ValueError as exc:
        raise RuntimeError(f"본문이 JSON 이 아님 ({exc})") from exc
    if not isinstance(data, dict) or "version" not in data:
        raise RuntimeError("본문에 version 이 없음")
    return data


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="healthcheck.py", description="mig-mq-server /health 확인")
    parser.add_argument("url", nargs="*", default=[], help=f"확인할 URL (기본 {DEFAULT_URL})")
    parser.add_argument("--timeout", type=float, default=5.0, help="요청 타임아웃 초 (기본 5)")
    parser.add_argument("--retries", type=int, default=1, help="시도 횟수 (기본 1)")
    parser.add_argument("--interval", type=float, default=2.0, help="재시도 간격 초 (기본 2)")
    parser.add_argument("--quiet", action="store_true", help="성공 시 아무것도 출력하지 않음")
    args = parser.parse_args(argv)
    if args.retries < 1 or args.timeout <= 0:
        print("healthcheck: --retries 는 1 이상, --timeout 은 0 보다 커야 합니다", file=sys.stderr)
        return EXIT_USAGE

    urls = [normalize(u) for u in (args.url or [DEFAULT_URL])]
    failed = False
    for url in urls:
        last = ""
        for attempt in range(args.retries):
            try:
                data = probe(url, args.timeout)
            except (urllib.error.URLError, OSError, RuntimeError) as exc:
                last = f"{exc.__class__.__name__}: {exc}"
                if attempt + 1 < args.retries:
                    time.sleep(args.interval)
                continue
            if not args.quiet:
                print(f"ok {url} version={data.get('version')} build={data.get('build')} "
                      f"src_sha256={data.get('src_sha256')}")
            break
        else:
            print(f"healthcheck: 실패 {url} ({last})", file=sys.stderr)
            failed = True
    return EXIT_FAIL if failed else EXIT_OK


if __name__ == "__main__":
    sys.exit(main())
