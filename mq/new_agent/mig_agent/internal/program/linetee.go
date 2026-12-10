package program

import "bytes"

// LineTee hands every complete line of a stream to a callback.
//
// **stderr needs this and NDJSONTee cannot do it.** NDJSONTee parses each line
// as a progress document and drops anything that is not JSON - which is every
// stderr line a program ever writes. stderr is plain text, so the only useful
// unit is "one line, as printed".
//
// A partial line is held until its newline arrives; Close flushes whatever is
// left, because a program that dies mid-line still said something and that
// last fragment is often the reason it died.
type LineTee struct {
	emit func(string)
	buf  bytes.Buffer
	// max bounds one line. A program that writes megabytes without a newline
	// must not grow this buffer without limit; at the cap the line is cut and
	// the remainder becomes the next line. 0 means the default.
	max int
}

// DefaultLineMax bounds a single line. The vendor's longest measured stderr
// line is far below this; the cap is for a program that misbehaves.
const DefaultLineMax = 64 * 1024

// NewLineTee builds a tee that calls emit once per line, without the newline.
func NewLineTee(emit func(string), max int) *LineTee {
	if max <= 0 {
		max = DefaultLineMax
	}
	return &LineTee{emit: emit, max: max}
}

// Feed consumes a chunk of the stream.
func (t *LineTee) Feed(p []byte) {
	if t == nil || t.emit == nil {
		return
	}
	t.buf.Write(p)
	for {
		data := t.buf.Bytes()
		i := bytes.IndexByte(data, '\n')
		if i < 0 {
			if t.buf.Len() > t.max {
				// No newline in sight and the buffer is over the cap: cut here
				// rather than hold it forever.
				t.send(string(data[:t.max]))
				rest := append([]byte(nil), data[t.max:]...)
				t.buf.Reset()
				t.buf.Write(rest)
				continue
			}
			return
		}
		line := string(bytes.TrimRight(data[:i], "\r"))
		rest := append([]byte(nil), data[i+1:]...)
		t.buf.Reset()
		t.buf.Write(rest)
		t.send(line)
	}
}

// Close flushes a trailing line that never got its newline.
func (t *LineTee) Close() {
	if t == nil || t.emit == nil || t.buf.Len() == 0 {
		return
	}
	t.send(string(bytes.TrimRight(t.buf.Bytes(), "\r\n")))
	t.buf.Reset()
}

// send drops blank lines. A program that pads its output with empty lines
// would otherwise fill the history with rows that say nothing.
func (t *LineTee) send(line string) {
	if len(bytes.TrimSpace([]byte(line))) == 0 {
		return
	}
	t.emit(line)
}
