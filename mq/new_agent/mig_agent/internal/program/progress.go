package program

import (
	"bytes"
	"encoding/json"
	"os"
	"strings"
	"sync"
	"time"
)

// Progress is one progress report from a portable program.
//
// The field names are generous on purpose: the real program's output format
// is unknown (plan §9 risk 10, "포터블 프로그램의 실제 인터페이스를 모른다"),
// so the parser accepts the plausible spellings and keeps the raw document
// for whoever ends up forwarding it.
type Progress struct {
	Percent  float64         `json:"percent"`
	Phase    string          `json:"phase,omitempty"`
	Message  string          `json:"message,omitempty"`
	At       string          `json:"at,omitempty"`
	Raw      json.RawMessage `json:"-"`
	Received time.Time       `json:"-"`
}

// ParseProgress decodes one progress document. It returns false for anything
// that is not a JSON object carrying at least one progress field, which is
// how a program's ordinary stdout line is told apart from an NDJSON report.
func ParseProgress(data []byte) (Progress, bool) {
	data = bytes.TrimSpace(data)
	if len(data) == 0 || data[0] != '{' {
		return Progress{}, false
	}
	var doc map[string]json.RawMessage
	if err := json.Unmarshal(data, &doc); err != nil {
		return Progress{}, false
	}
	var p Progress
	found := false
	for _, key := range []string{"percent", "progress", "percentage", "pct"} {
		if raw, ok := doc[key]; ok {
			var f float64
			if err := json.Unmarshal(raw, &f); err == nil {
				p.Percent, found = f, true
				break
			}
			var s string
			if err := json.Unmarshal(raw, &s); err == nil {
				if f, ok := parseFloat(s); ok {
					p.Percent, found = f, true
					break
				}
			}
		}
	}
	// process_name is the vendor program's own word for the step
	// (ZConLinuxCloudAgent prints start/error/unknown). It is informational -
	// rest-api derives the migration's stage from its own orchestration, not
	// from this - but dropping it would lose the only hint an operator has
	// about what the program was doing.
	// **`backup_name` is last on purpose.** ZConLinuxCloudAgent gives no
	// phase-family key at all - its progress lines carry
	// `time · type · operation · event · system_name · job_name ·
	// backup_name · process_type · percent · message` (2026-09-30, read from a
	// 43,755-byte backup stdout). So `phase` stayed empty in every report and
	// an operator saw a percentage with no word for what it belonged to.
	//
	// `backup_name` is the item being worked on (`root` · `boot` · `efi`) and
	// it rides **the same lines that carry the percentage**, so it costs
	// nothing to read. It is a *target*, not a step, and a vendor that starts
	// sending a real `phase` should win over it - hence last.
	//
	// ## **Do not add `operation` to this list.** Measured 2026-10-14.
	//
	// It is tempting: the vendor sends `operation` on **2,699 of 2,699** JSON
	// lines (`backup` 2,490 - `recovery` 249) and it is the only
	// phase-family key it ever sends - `phase`, `stage`, `step`, `state` and
	// `process_name` are **0 rows, all 2,699**. Adding it *last* looks free,
	// because `backup_name` would still win on the 2,533 lines that name an
	// archive and only the 166 nameless ones would gain a word.
	//
	// **It is not free, and the reason is `Store.Set` below.** That carries
	// the previous phase forward when a line's phase is empty, which is what
	// keeps `root` on screen while the vendor's nameless lines go by. Give
	// those lines a phase and the carry-forward never fires: `backup` or
	// `recovery` **overwrites** the archive name in
	// `migration_command.sProgressPhase`. The nameless lines are not a
	// separate stage - 136 of the 166 are `recovery`+`log` interleaved with
	// recovery lines that *do* name `root`/`boot`/`efi` - so this is a real
	// loss on a live job, in exchange for a word already held by
	// `migration_command.sKind`. `TestATextOnlyLineKeepsThePercentageAnd...`
	// fails on exactly this; it was written for the empty `backup_name` and
	// it catches `operation` too.
	//
	// **rest-api's side is different and may add it** (`PHASE_KEYS` in
	// `api/src/report/progresslog.ts`): that parse stores one row per line
	// and deliberately does *not* copy this carry-forward, so there the 166
	// rows are pure gain. **So the two lists are allowed to differ here -
	// despite the comment there asking them to match.** If they do, this is
	// the measurement that says why.
	for _, key := range []string{"phase", "stage", "step", "state", "process_name", "backup_name"} {
		if s := stringField(doc, key); s != "" {
			p.Phase, found = s, true
			break
		}
	}
	if s := stringField(doc, "message"); s != "" {
		p.Message = s
	} else if s := stringField(doc, "detail"); s != "" {
		p.Message = s
	}
	for _, key := range []string{"at", "time", "timestamp", "ts"} {
		if s := stringField(doc, key); s != "" {
			p.At = s
			break
		}
	}
	if !found {
		return Progress{}, false
	}
	p.Raw = append(json.RawMessage(nil), data...)
	return p, true
}

func stringField(doc map[string]json.RawMessage, key string) string {
	raw, ok := doc[key]
	if !ok {
		return ""
	}
	var s string
	if err := json.Unmarshal(raw, &s); err != nil {
		return ""
	}
	return s
}

func parseFloat(s string) (float64, bool) {
	var f float64
	if err := json.Unmarshal([]byte(s), &f); err != nil {
		return 0, false
	}
	return f, true
}

// Store keeps the latest progress only.
//
// Plan §2: "진행률만 예외로 최신 1건만 유지" - a stale percentage has no
// value, so nothing is queued and nothing is retried.
//
// OnSet is the V6 hook: every distinct report is handed to the reporter as it
// arrives (progress_source = agent|both). It is called outside the lock and
// must not block - report.Reporter.Progress only drops it in a slot.
type Store struct {
	// OnSet is called for each distinct progress report, in order.
	OnSet func(Progress)

	mu      sync.Mutex
	latest  Progress
	have    bool
	updates int
	changed time.Time
}

// Set records a new progress report.
func (s *Store) Set(p Progress, now time.Time) {
	s.mu.Lock()
	if s.have && bytes.Equal(s.latest.Raw, p.Raw) {
		// identical document: not an update, the watchdog must not be fooled
		s.mu.Unlock()
		return
	}
	// **Carry forward what this line does not say.** The vendor splits its
	// backup output in two: `event: monit` lines have the percentage and an
	// **empty** message (95 of 95, measured 2026-09-30), while `event: log`
	// lines have the sentence and `percent: 0`. Whichever kind happens to be
	// last in the send window is what rest-api sees.
	//
	// So without this, a backup shows either a percentage with no words or a
	// sentence with the percentage reset to zero. Recovery does not have the
	// problem - there the `monit` lines carry both - which is why it looked
	// fine and the backup did not.
	//
	// The percentage is clamped **within one run**. A Store lives for one
	// program execution, so a rewind here is always the zero from a text-only
	// line, never a genuine restart - a restart gets a new Store. That is also
	// why the clamp belongs here and not in rest-api: the receiver cannot tell
	// the two apart, and a clamp there would swallow a real restart's rewind.
	if s.have {
		if p.Message == "" {
			p.Message = s.latest.Message
		}
		if p.Phase == "" {
			p.Phase = s.latest.Phase
		}
		if p.Percent < s.latest.Percent {
			p.Percent = s.latest.Percent
		}
	}
	p.Received = now
	s.latest, s.have, s.changed = p, true, now
	s.updates++
	cb := s.OnSet
	s.mu.Unlock()
	if cb != nil {
		cb(p)
	}
}

// Latest returns the most recent report.
func (s *Store) Latest() (Progress, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.latest, s.have
}

// Updates is the number of distinct reports seen.
func (s *Store) Updates() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.updates
}

// LastChange is when the progress last changed; zero when it never did.
func (s *Store) LastChange() time.Time {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.changed
}

// FileWatcher polls $MIG_PROGRESS_FILE (plan §5.2 mode A). The program writes
// it atomically; the agent only ever reads it, so a torn read is impossible
// and an unparsable file is simply ignored until the next tick.
type FileWatcher struct {
	Path  string
	store *Store
	last  []byte
}

// NewFileWatcher watches path and feeds store.
func NewFileWatcher(path string, store *Store) *FileWatcher {
	return &FileWatcher{Path: path, store: store}
}

// Poll reads the file once. It returns true when a new report was stored.
func (w *FileWatcher) Poll(now time.Time) bool {
	data, err := os.ReadFile(w.Path)
	if err != nil || len(data) == 0 {
		return false
	}
	if bytes.Equal(data, w.last) {
		return false
	}
	w.last = append([]byte(nil), data...)
	p, ok := ParseProgress(data)
	if !ok {
		return false
	}
	before := w.store.Updates()
	w.store.Set(p, now)
	return w.store.Updates() != before
}

// NDJSONTee is the stdout progress mode: every line written by the program is
// passed through to stdout.log unchanged and, if it happens to be a JSON
// progress object, also handed to the store.
//
// Passing the line through matters - the operator's stdout.log must be what
// the program actually printed, not what the agent decided to keep.
type NDJSONTee struct {
	store *Store
	now   func() time.Time
	buf   bytes.Buffer

	// selector decides which lines carry progress at all. Without it every
	// JSON line with a "percent" field counts, and that is wrong for at
	// least one real program: ZConLinuxCloudAgent prints log lines carrying
	// "percent":1 forever, so a job at 42% falls back to 1% on the next log
	// line (measured 2026-09-22, PORTABLE_BACKUP_FACTS.md §2).
	selector *LineSelector

	// failWhen marks the lines by which a program says it failed, and
	// reported holds the first such line's message. Some programs exit 0
	// after failing - ZConLinuxCloudAgent does, measured 2026-09-22 - so the
	// exit code alone would report a backup that never happened as a success.
	failWhen *LineSelector

	// failSeverities are the severity tags of a **plain-text** line that mean
	// "this program failed". See textFailure for why this is a position and
	// not a substring.
	failSeverities []string
	reported       string

	// onText receives lines that did **not** become a progress report. The
	// vendor prints plain text in some modes (recoveryready · setupbootdisk,
	// measured 2026-10-06) and those lines carry the only progress detail
	// that mode produces - dropping them left a 76-second stretch blank.
	onText func(string)
}

// LineSelector keeps the lines that match any of its rules. It is
// configuration, not code, because every program names its fields
// differently - hard-coding one vendor's vocabulary is what made the
// 42%-to-1% bug possible in the first place.
//
// More than one rule is needed in practice: ZConLinuxCloudAgent v2 marks an
// engine failure with `"type":"failed"` but a command-level error (bad JSON,
// missing repository) with `"status":"ERROR"`. One rule would catch half the
// failures and report the rest as success.
type LineSelector struct {
	// Key/Values is the single-rule form, kept because most uses need only
	// one (the progress selector does).
	Key    string
	Values []string
	// Rules are additional key/value rules; a line matching **any** of them
	// is accepted.
	Rules []LineRule
}

// LineRule is one field-equals-value test.
type LineRule struct {
	Key   string
	Value string
}

func (s *LineSelector) empty() bool {
	return s == nil || ((s.Key == "" || len(s.Values) == 0) && len(s.Rules) == 0)
}

// Accepts reports whether this document matches.
func (s *LineSelector) Accepts(doc map[string]json.RawMessage) bool {
	if s.empty() {
		return true // nothing configured: every parsable line counts
	}
	if s.Key != "" {
		got := stringField(doc, s.Key)
		for _, want := range s.Values {
			if got == want {
				return true
			}
		}
	}
	for _, rule := range s.Rules {
		if rule.Key != "" && stringField(doc, rule.Key) == rule.Value {
			return true
		}
	}
	return false
}

// describe names the first key a rule looks at, for the fallback message.
func (s *LineSelector) describe() string {
	if s == nil {
		return ""
	}
	if s.Key != "" {
		return s.Key
	}
	if len(s.Rules) > 0 {
		return s.Rules[0].Key
	}
	return ""
}

// NewNDJSONTee builds a tee feeding store.
func NewNDJSONTee(store *Store, now func() time.Time) *NDJSONTee {
	if now == nil {
		now = time.Now
	}
	return &NDJSONTee{store: store, now: now}
}

// Select restricts which lines are read as progress.
func (t *NDJSONTee) Select(sel *LineSelector) *NDJSONTee {
	t.selector = sel
	return t
}

// FailTextSeverities sets the severity tags that mean failure on a plain-text
// line. Empty disables the check.
func (t *NDJSONTee) FailTextSeverities(sev []string) *NDJSONTee {
	t.failSeverities = sev
	return t
}

// textFailure reports whether a plain-text line announces a failure, by the
// **severity tag in second position**.
//
// ## Why position, and never a substring
//
// The vendor's plain-text modes print `[timestamp][severity][item] message`:
//
//	[2026.10.18 09:24:57][ERROR][root] setting failed. cp exit code:1
//
// **And a successful run's very first line is:**
//
//	[2026.10.17 13:42:28][Z000]Open Error OptionConfigAgent.zct
//
// Measured over the stdout of five runs stored in `migration_log_file`
// (2026-10-18): the `[ERROR]` tag appears in 0 of 4 successful runs and in the
// 1 failing run, while the substring `error` appears in **2 of the 4
// successful ones** - both of them `recoveryready` and `setupbootdisk`, i.e.
// exactly the two kinds this check exists for. A `grep -i error` rule would
// have failed every successful run of the kinds it was written to fix, on
// their first line.
//
// So: the tag is read from its position, and a message body is never
// consulted. `[root]`, `[boot]`, `[boot_efi]` sit in the same brackets one
// place further along and are **item tags, not severities** (24 `[root]` lines
// in one successful run) - which is the other way to get this wrong.
//
// Lines with no tags at all are ignored. The vendor leaks its children's raw
// stderr into stdout (`cp: cannot stat ...`), and that text is whatever the
// child chose to write; it cannot be a verdict.
func (t *NDJSONTee) textFailure(line string) (severity string, failed bool) {
	if len(t.failSeverities) == 0 || !strings.HasPrefix(line, "[") {
		return "", false
	}
	first := strings.IndexByte(line, ']')
	if first < 0 || first+1 >= len(line) || line[first+1] != '[' {
		return "", false
	}
	rest := line[first+2:]
	second := strings.IndexByte(rest, ']')
	if second < 0 {
		return "", false
	}
	tag := rest[:second]
	for _, want := range t.failSeverities {
		if strings.EqualFold(tag, want) {
			return tag, true
		}
	}
	return "", false
}

// FailWhen sets the lines that mean "this program failed".
func (t *NDJSONTee) FailWhen(sel *LineSelector) *NDJSONTee {
	t.failWhen = sel
	return t
}

// ReportedFailure is the message of the first failure line, "" when there was
// none.
func (t *NDJSONTee) ReportedFailure() string {
	if t == nil {
		return ""
	}
	return t.reported
}

// maxLine bounds the line buffer: a program printing one endless line must
// not grow the agent's heap.
const maxLine = 1 << 20

// Feed consumes a chunk of the program's stdout.
func (t *NDJSONTee) Feed(p []byte) {
	for len(p) > 0 {
		i := bytes.IndexByte(p, '\n')
		if i < 0 {
			if t.buf.Len()+len(p) <= maxLine {
				t.buf.Write(p)
			}
			return
		}
		if t.buf.Len()+i <= maxLine {
			t.buf.Write(p[:i])
		}
		t.line(t.buf.Bytes())
		t.buf.Reset()
		p = p[i+1:]
	}
}

// Flush consumes whatever is left without a trailing newline.
func (t *NDJSONTee) Flush() {
	if t.buf.Len() > 0 {
		t.line(t.buf.Bytes())
		t.buf.Reset()
	}
}

// OnText sets the callback for lines that do not become a progress report.
func (t *NDJSONTee) OnText(fn func(string)) *NDJSONTee {
	t.onText = fn
	return t
}

// text hands a line to onText, trimmed, skipping blanks. A program that pads
// its output with empty lines must not fill the history with rows that say
// nothing.
func (t *NDJSONTee) text(b []byte) {
	if t.onText == nil {
		return
	}
	line := string(bytes.TrimRight(b, "\r\n"))
	if len(bytes.TrimSpace([]byte(line))) == 0 {
		return
	}
	t.onText(line)
}

func (t *NDJSONTee) line(b []byte) {
	// **Before anything that depends on configuration.** The plain-text
	// verdict check used to sit inside the `needDoc` branch, which only runs
	// when a selector or a JSON failure rule is configured - so an install
	// with neither got no verdict check at all, which is the opposite of what
	// a default-on check is for.
	if t.reported == "" {
		if line := strings.TrimRight(string(b), "\r\n"); len(line) > 0 {
			if _, failed := t.textFailure(line); failed {
				t.reported = line
			}
		}
	}

	needDoc := !t.selector.empty() || !t.failWhen.empty()
	if needDoc {
		var doc map[string]json.RawMessage
		if err := json.Unmarshal(b, &doc); err != nil {
			// **Not JSON is not nothing.** The vendor prints plain text in
			// some modes and that text is the only progress detail they give
			// (§5.1.2.2); dropping it here left 152 lines of one run
			// invisible. It cannot be a progress *value* - there are no
			// numbers to trust - so it goes out as text.
			//
			// The verdict check already ran, above.
			t.text(b)
			return
		}
		// The failure check runs over **every** line, not only the ones the
		// progress selector keeps: a program announcing "cannot parse your
		// document" does it on a line that carries no progress at all.
		if !t.failWhen.empty() && t.reported == "" && t.failWhen.Accepts(doc) {
			t.reported = stringField(doc, "message")
			if t.reported == "" {
				key := t.failWhen.describe()
				t.reported = "the program reported " + key + "=" + stringField(doc, key)
			}
		}
		if !t.selector.empty() && !t.selector.Accepts(doc) {
			// JSON 이지만 이 설정이 고르지 않은 event 다. **텍스트로도 보내지
			// 않는다** — 운영자가 일부러 걸러 둔 종류이고, 텍스트로 돌려보내면
			// 그 설정이 아무 효과도 없게 된다.
			return
		}
	}
	if p, ok := ParseProgress(b); ok {
		t.store.Set(p, t.now())
		return
	}
	// JSON 으로는 읽혔지만 진행률 필드가 없는 줄이다(퍼센트도 단계도 없다).
	// 문장이 있을 수 있으므로 텍스트로 보낸다.
	t.text(b)
}
