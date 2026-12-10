"""ZConverter 구조도 — 그림 치수 측정기 (2026-10-14).

브라우저 없이 `docs/구조도-{일반,상세}.html` 의 <svg> 다섯 장을 재서
글자가 상자를 뚫는지 · 서로 겹치는지 · 선이 상자를 관통하는지 찾는다.

사용:  python3 -I svgfit.py <html> [<html> …] [-v] [-n N]
       -v  항목별로 전부 찍는다
       -n  N 번째 그림만

────────────────────────────────────────────────────────────────────
폭 모델의 근거 — 이 세 줄이 이 자의 핵심이다. 없으면 다음 사람이 또 속는다.

1. font-size 는 문서의 <style> 에서 **클래스별로 읽는다.** 표를 코드에 박지 않는다.
2. **`font-size` 속성은 무시한다.** SVG presentation attribute 는 author origin 의
   맨 앞에 들어가 `.s{font-size:11px}` 같은 **어떤 CSS 규칙에도 진다.** 2026-10-14 에
   이것을 몰라 축소 9곳이 브라우저에서 하나도 먹지 않았고 사용자가 겹침을 봤다.
   글자를 줄이려면 `style="font-size:…px"`(인라인 선언) 를 쓰거나 줄을 쪼개라.
3. 모노 글꼴 클래스(`.s`·`.st`·`.stamp` — CSS 에 `--mono` 가 든 것)는 **공백과 `·` 도
   0.60em** 이다. 비례 글꼴 기준(공백 0.30)으로 재면 폭을 과소평가한다.
────────────────────────────────────────────────────────────────────

폭 모델 (호출자 지정)
  한글·전각·그 밖의 비-ASCII   1.00 em
  숫자 · 대문자                0.60 em
  소문자                       0.52 em
  공백                         0.30 em
  '·'                          0.42 em
  그 밖 ASCII 구두점           0.35 em
  class="s" 는 IBM Plex Mono — ASCII 전부 0.60 em

font-size 는 **문서의 <style> 에서 직접 읽는다**(기억으로 적지 않는다).
글자 높이 = font-size × 1.2 (베이스라인 위 0.9 · 아래 0.3).
상자 = 글자 기준점(x,y)을 품는 가장 작은 <rect>. class="vm"(관리 VM 경계)는 상자로 세지 않는다.

판정
  OVER  상자 안 글자가 좌·우 여유 4px 을 못 지킴
  VB    글자가 viewBox 밖으로 4px 여유를 못 지킴
  TT    글자 ∩ 글자          (2px 넘게 겹칠 때)
  TS    글자 ∩ <line>·<path> (2px 넘게 파고들 때)
  TR    글자 ∩ <rect> 테두리  (그 글자를 품지 않는 상자의 변을 가로지름)
  FR    글자가 자기를 품는 상자·틀의 위·아래 변에 3px 도 못 띄움 (음수면 가로지른 것)
  XB    선 ∩ <rect> 관통      (화살표가 상자를 뚫고 지나감 · 끝점이 그 상자 안이면
                              「가리키는 것」이라 세지 않는다. vm·grp·grp-solid·ctr
                              은 테두리/틀이라 지나가도 된다)
"""
import io, re, sys, html, unicodedata

PAD_BOX = 6.0   # 상자 좌우 여유 합격선 (2026-10-14: 실물에서 4px 는 겹쳐 보여 6px 로 올림)
PAD_HIT = 2.0   # 겹침 판정 여유
PAD_FRM = 3.0   # 글자와 자기 상자·틀의 위·아래 변 사이 여유 합격선
                # 2026-10-15 에 생긴 검사다. TR 은 「그 글자를 품지 **않는**」 상자만 보므로
                # 바깥 틀(class="vm") 안쪽 맨 윗줄에 붙은 라벨을 한 번도 보지 않았다 —
                # 그날 사용자가 눈으로 「⑤ 보고」가 테두리를 가로지르는 것을 찾아냈고
                # (실측 -6.4px) OVER·TR 은 0 이었다. 그때 걸렸어야 할 7곳이 1.7 ~ -6.4px,
                # 고친 뒤가 3.6 ~ 4.6px 이라 그 사이인 3.0 을 선으로 잡았다.

# ---------------------------------------------------------------- 폭 모델
MONO_CLASSES = set()   # font_sizes() 가 CSS 에서 채운다

def char_w(ch, mono):
    o = ord(ch)
    if mono:
        # IBM Plex Mono — ASCII 는 전부 0.60 (공백 포함). '·' 도 모노 자간.
        if o < 128 or ch == '·':
            return 0.60
        return 1.00               # 한글 대체 글꼴
    if ch == ' ':
        return 0.30
    if ch == '·':            # ·
        return 0.42
    if o < 128:
        if ch.isdigit() or ch.isupper():
            return 0.60
        if ch.islower():
            return 0.52
        return 0.35
    if unicodedata.east_asian_width(ch) in ('W', 'F'):
        return 1.00
    return 1.00                   # → ① ㉯ ∥ … 보수적으로 전각

def text_w(s, fs, mono):
    return sum(char_w(c, mono) for c in html.unescape(s)) * fs

# ---------------------------------------------------------------- 파싱
def attrs(frag):
    return dict(re.findall(r'([a-zA-Z0-9_:-]+)="([^"]*)"', frag))

def font_sizes(doc):
    """<style> 에서 .cls{...font-size:Npx...} 와 모노 글꼴 여부를 읽는다."""
    fs = {}
    MONO_CLASSES.clear()
    for m in re.finditer(r'\.([a-zA-Z][\w-]*)\s*\{([^}]*)\}', doc):
        cls, body = m.group(1), m.group(2)
        g = re.search(r'font-size:\s*([\d.]+)px', body)
        if g:
            fs[cls] = float(g.group(1))
        if '--mono' in body:
            MONO_CLASSES.add(cls)
    return fs

def parse(svg, FS):
    body = re.sub(r'<defs\b.*?</defs>', '', svg, flags=re.S)
    vb = [float(v) for v in re.split(r'[\s,]+',
          re.search(r'viewBox="([^"]*)"', svg).group(1).strip())]

    rects = []
    for m in re.finditer(r'<rect\b[^>]*/>', body):
        a = attrs(m.group(0))
        cls = a.get('class', '')
        rects.append(dict(x=float(a['x']), y=float(a['y']),
                          w=float(a['width']), h=float(a['height']),
                          cls=cls, vm=(cls == 'vm')))
    boxes = [r for r in rects if not r['vm']]

    texts = []
    for m in re.finditer(r'<text\b([^>]*)>(.*?)</text>', body, re.S):
        a = attrs(m.group(1))
        clist = a.get('class', '').split()
        cls = clist[0] if clist else ''
        fs = FS.get(cls, 12.0)
        if cls not in FS and 'font-size' in a:
            fs = float(a['font-size'])        # 맞는 CSS 규칙이 없을 때만 속성이 먹는다
        st = re.search(r'font-size:\s*([\d.]+)px', a.get('style', ''))
        if st:
            fs = float(st.group(1))           # 인라인 style 은 CSS 규칙을 이긴다
        mono = cls in MONO_CLASSES
        anchor = a.get('text-anchor', 'start')
        bx, by = float(a['x']), float(a['y'])
        inner = m.group(2)

        lines = []
        if '<tspan' in inner:
            cy = by
            lead = inner.split('<tspan', 1)[0]
            if lead.strip():
                lines.append((bx, by, lead))
            for t in re.finditer(r'<tspan\b([^>]*)>(.*?)</tspan>', inner, re.S):
                ta = attrs(t.group(1))
                lx = float(ta['x']) if 'x' in ta else bx
                if 'y' in ta:
                    cy = float(ta['y'])
                elif 'dy' in ta:
                    cy = cy + float(ta['dy'])
                lines.append((lx, cy, re.sub(r'<[^>]+>', '', t.group(2))))
        else:
            lines = [(bx, by, re.sub(r'<[^>]+>', '', inner))]

        for lx, ly, s in lines:
            w = text_w(s, fs, mono)
            x0 = lx if anchor == 'start' else (lx - w if anchor == 'end' else lx - w / 2.0)
            texts.append(dict(cls=' '.join(clist), base=cls, fs=fs,
                              x0=x0, x1=x0 + w, y0=ly - fs * 0.9, y1=ly + fs * 0.3,
                              ax=lx, ay=ly, s=s.strip()))

    segs = []
    for m in re.finditer(r'<line\b[^>]*/>', body):
        a = attrs(m.group(0))
        segs.append((float(a['x1']), float(a['y1']), float(a['x2']), float(a['y2']),
                     'line.' + a.get('class', '')))
    for m in re.finditer(r'<path\b([^>]*)/>', body):
        a = attrs(m.group(1))
        d = a.get('d', '')
        if not d or 'z' in d.lower():
            continue
        cx = cy = None
        for cmd, arg in re.findall(r'([MHVmhv])\s*([-\d.,\s]+)', d):
            nums = [float(v) for v in re.split(r'[,\s]+', arg.strip()) if v]
            if cmd in 'Mm':
                cx, cy = nums[0], nums[1]
            elif cmd in 'Hh':
                for nx in nums:
                    segs.append((cx, cy, nx, cy, 'path')); cx = nx
            elif cmd in 'Vv':
                for ny in nums:
                    segs.append((cx, cy, cx, ny, 'path')); cy = ny
    return vb, rects, boxes, texts, segs

# ---------------------------------------------------------------- 판정
def box_of(t, boxes):
    c = [r for r in boxes
         if r['x'] <= t['ax'] <= r['x'] + r['w'] and r['y'] <= t['ay'] <= r['y'] + r['h']]
    return min(c, key=lambda r: r['w'] * r['h']) if c else None

def seg_cuts(t, seg):
    x1, y1, x2, y2 = seg[:4]
    a, b = t['x0'] + PAD_HIT, t['x1'] - PAD_HIT
    c, d = t['y0'] + PAD_HIT, t['y1'] - PAD_HIT
    if b <= a or d <= c:
        return False
    if abs(x1 - x2) < 1e-9:
        return a <= x1 <= b and min(y1, y2) <= d and max(y1, y2) >= c
    if abs(y1 - y2) < 1e-9:
        return c <= y1 <= d and min(x1, x2) <= b and max(x1, x2) >= a
    return False

FRAME = {'vm', 'grp', 'grp-solid', 'ctr'}   # 테두리·틀 — 선이 지나가도 된다

def pierced(rects, segs_by_path):
    """선이 상자를 관통하는지. 끝점이 그 상자 안이면 「가리키는 것」이라 뺀다."""
    out = []
    solid = [r for r in rects if r['cls'] not in FRAME]
    for cls, pts in segs_by_path:
        ex, ey = pts[-1]
        for (x1, y1), (x2, y2) in zip(pts, pts[1:]):
            for r in solid:
                X0, Y0 = r['x'] + 3, r['y'] + 3
                X1, Y1 = r['x'] + r['w'] - 3, r['y'] + r['h'] - 3
                if X0 <= ex <= X1 and Y0 <= ey <= Y1:
                    continue
                if abs(y1 - y2) < 1e-9:
                    lo, hi = sorted((x1, x2))
                    hit = Y0 < y1 < Y1 and lo < X1 and X0 < hi
                else:
                    lo, hi = sorted((y1, y2))
                    hit = X0 < x1 < X1 and lo < Y1 and Y0 < hi
                if hit:
                    out.append((cls, r['cls'], (r['x'], r['y'], r['w'], r['h'])))
    return sorted(set(out))

def measure(svg, FS):
    vb, rects, boxes, texts, segs = parse(svg, FS)
    over, vbad, tt, ts, tr, fr = [], [], [], [], [], []

    for t in texts:
        b = box_of(t, boxes)
        t['box'] = b
        if b:
            r = t['x1'] - (b['x'] + b['w'] - PAD_BOX)
            l = (b['x'] + PAD_BOX) - t['x0']
            if r > 0.5 or l > 0.5:
                over.append(dict(px=max(r, l), side='R' if r >= l else 'L',
                                 s=t['s'], cls=t['cls'], box=b))
        vx0, vy0, vx1, vy1 = vb[0], vb[1], vb[0] + vb[2], vb[1] + vb[3]
        r = t['x1'] - (vx1 - PAD_BOX); l = (vx0 + PAD_BOX) - t['x0']
        if r > 0.5 or l > 0.5:
            vbad.append(dict(px=max(r, l), s=t['s'], cls=t['cls']))

    for i in range(len(texts)):
        for j in range(i + 1, len(texts)):
            a, b = texts[i], texts[j]
            ox = min(a['x1'], b['x1']) - max(a['x0'], b['x0'])
            oy = min(a['y1'], b['y1']) - max(a['y0'], b['y0'])
            if ox > PAD_HIT and oy > PAD_HIT:
                tt.append((a['s'], b['s'], round(ox, 1), round(oy, 1)))

    for t in texts:
        for s in segs:
            if seg_cuts(t, s):
                ts.append((t['s'], s[4], tuple(round(v, 1) for v in s[:4])))
                break

    for t in texts:
        a, b = t['x0'] + PAD_HIT, t['x1'] - PAD_HIT
        c, d = t['y0'] + PAD_HIT, t['y1'] - PAD_HIT
        for r in rects:
            if r['vm'] or r is t.get('box'):
                continue   # 자기 상자를 뚫은 것은 OVER 로 이미 셌다
            rx0, ry0, rx1, ry1 = r['x'], r['y'], r['x'] + r['w'], r['y'] + r['h']
            inter = a < rx1 and rx0 < b and c < ry1 and ry0 < d
            inside = rx0 <= a and b <= rx1 and ry0 <= c and d <= ry1
            if inter and not inside:
                tr.append((t['s'], r['cls'], (r['x'], r['y'], r['w'], r['h'])))
                break

    # FR — 글자를 품는 상자·틀의 위·아래 변까지 여유. OVER 가 좌·우만 보므로 세로는
    # 여기서 본다. 틀(vm)도 대상이다 — 라벨이 틀 안쪽 맨 윗줄에 붙는 것이 실제 사고였다.
    for t in texts:
        for r in rects:
            rx0, ry0 = r['x'], r['y']
            rx1, ry1 = r['x'] + r['w'], r['y'] + r['h']
            if not (rx0 - PAD_HIT <= t['ax'] <= rx1 and ry0 <= t['ay'] <= ry1):
                continue                      # 그 상자가 품는 글자만 본다
            up, dn = t['y0'] - ry0, ry1 - t['y1']
            if min(up, dn) < PAD_FRM:
                fr.append((round(min(up, dn), 1), '윗변' if up <= dn else '아랫변',
                           r['cls'] or '(무class)', (r['x'], r['y'], r['w'], r['h']), t['s']))

    body = re.sub(r'<defs\b.*?</defs>', '', svg, flags=re.S)
    sbp = []
    for m in re.finditer(r'<path class="([\w-]+)"[^>]*\bd="([^"]*)"', body):
        pts, cx, cy = [], 0.0, 0.0
        for c0, pv, qv in re.findall(r'([MHV])\s*(-?[\d.]+)(?:,(-?[\d.]+))?', m.group(2)):
            if c0 == 'M': cx, cy = float(pv), float(qv)
            elif c0 == 'H': cx = float(pv)
            else: cy = float(pv)
            pts.append((cx, cy))
        if len(pts) > 1:
            sbp.append((m.group(1), pts))
    xb = pierced(rects, sbp)
    return over, vbad, tt, ts, tr, xb, sorted(fr)

def run(path, v, only):
    doc = io.open(path, encoding='utf-8').read()
    FS = font_sizes(doc)
    tot = [0, 0, 0, 0, 0, 0, 0]
    print('##### %s' % path)
    for i, svg in enumerate(re.findall(r'<svg\b.*?</svg>', doc, re.S), 1):
        if only and i != only:
            continue
        over, vbad, tt, ts, tr, xb, fr = measure(svg, FS)
        for k, n in enumerate((len(over), len(vbad), len(tt), len(ts),
                               len(tr), len(xb), len(fr))):
            tot[k] += n
        print('=== svg%d  OVER %d · VB %d · TT %d · TS %d · TR %d · XB %d · FR %d'
              % (i, len(over), len(vbad), len(tt), len(ts), len(tr), len(xb), len(fr)))
        if v:
            for o in sorted(over, key=lambda z: -z['px']):
                bb = o['box']
                print('  OVER %s +%5.1fpx  [%s in %s %g,%g %gx%g]  %s'
                      % (o['side'], o['px'], o['cls'], bb['cls'], bb['x'], bb['y'],
                         bb['w'], bb['h'], o['s']))
            for o in sorted(vbad, key=lambda z: -z['px']):
                print('  VB   +%5.1fpx  [%s]  %s' % (o['px'], o['cls'], o['s']))
            for a, b, ox, oy in tt:
                print('  TT   %sx%s  「%s」 ∩ 「%s」' % (ox, oy, a, b))
            for a, k, g in ts:
                print('  TS   %-10s %s  ∩ 「%s」' % (k, g, a))
            for a, cl, g in tr:
                print('  TR   rect.%-8s %s  ∩ 「%s」' % (cl, g, a))
            for lc, rc, g in xb:
                print('  XB   선.%-7s 관통 rect.%-9s %s' % (lc, rc, g))
            for px, side, cl, g, a in fr:
                print('  FR   %s %+5.1fpx  rect.%-8s %s  「%s」' % (side, px, cl, g, a))
    print('--- 합계  OVER %d · VB %d · TT %d · TS %d · TR %d · XB %d · FR %d'
          % tuple(tot))
    return sum(tot)


def main():
    v = '-v' in sys.argv
    only = None
    args = sys.argv[1:]
    if '-n' in args:
        k = args.index('-n'); only = int(args[k + 1]); del args[k:k + 2]
    paths = [a for a in args if not a.startswith('-')]
    bad = 0
    for p in paths:
        bad += run(p, v, only)
    sys.exit(1 if bad else 0)


if __name__ == '__main__':
    main()
