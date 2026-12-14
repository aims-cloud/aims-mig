// Package backoff implements the retry delay the plan asks for: 1 → 2 → 4 →
// … → 60 seconds with jitter, reset on the first success. The "after" cursor
// is never touched while backing off (contract v3 §2).
package backoff

import (
	"math/rand"
	"time"
)

// Defaults from the plan (§2 "5xx·네트워크 오류는 지수 백오프(1→60초, 지터)").
const (
	DefaultBase   = 1 * time.Second
	DefaultMax    = 60 * time.Second
	DefaultFactor = 2.0
	DefaultJitter = 0.2 // +/- 20 %
)

// Backoff is not safe for concurrent use; the agent's poll loop is serial.
type Backoff struct {
	Base   time.Duration
	Max    time.Duration
	Factor float64
	Jitter float64 // fraction of the delay, 0 disables (tests want determinism)

	attempt int
	rnd     *rand.Rand
}

// New returns a backoff with the plan's defaults.
func New() *Backoff {
	return &Backoff{
		Base:   DefaultBase,
		Max:    DefaultMax,
		Factor: DefaultFactor,
		Jitter: DefaultJitter,
		rnd:    rand.New(rand.NewSource(time.Now().UnixNano())),
	}
}

// Attempt is the number of consecutive failures so far.
func (b *Backoff) Attempt() int { return b.attempt }

// Reset clears the failure count; call it after every success.
func (b *Backoff) Reset() { b.attempt = 0 }

// Next returns the delay for the next retry and advances the sequence.
func (b *Backoff) Next() time.Duration {
	if b.Base <= 0 {
		b.Base = DefaultBase
	}
	if b.Max <= 0 {
		b.Max = DefaultMax
	}
	if b.Factor < 1 {
		b.Factor = DefaultFactor
	}
	d := float64(b.Base)
	for i := 0; i < b.attempt; i++ {
		d *= b.Factor
		if d >= float64(b.Max) {
			d = float64(b.Max)
			break
		}
	}
	b.attempt++
	if b.Jitter > 0 {
		if b.rnd == nil {
			b.rnd = rand.New(rand.NewSource(time.Now().UnixNano()))
		}
		delta := d * b.Jitter
		d = d - delta + 2*delta*b.rnd.Float64()
	}
	if d < 0 {
		d = 0
	}
	if d > float64(b.Max)*(1+b.Jitter) {
		d = float64(b.Max) * (1 + b.Jitter)
	}
	return time.Duration(d)
}
