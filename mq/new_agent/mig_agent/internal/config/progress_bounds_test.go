package config

import "testing"

// progress_batch_max must refuse anything above rest-api's own batch limit
// (REPORT_PROGRESS_BATCH_MAX = 500): a larger request is answered 422 and
// **every item in it is lost**, so the ceiling belongs in the parser rather
// than in a comment nobody reads.
func TestProgressBatchMaxRefusesAValueRestAPIWouldReject(t *testing.T) {
	for _, tc := range []struct {
		v  string
		ok bool
	}{{"200", true}, {"500", true}, {"501", false}, {"0", false}} {
		c := Defaults()
		err := c.apply(map[string]string{"progress_batch_max": tc.v})
		if (err == nil) != tc.ok {
			t.Fatalf("progress_batch_max=%s: err=%v, expected accepted=%v", tc.v, err, tc.ok)
		}
	}
}

// The queue bound is the memory bound, so 0 (which would mean "drop every
// line") must not be accepted silently.
func TestProgressQueueMaxRefusesZero(t *testing.T) {
	c := Defaults()
	if err := c.apply(map[string]string{"progress_queue_max": "0"}); err == nil {
		t.Fatal("progress_queue_max=0 was accepted; it would drop every line")
	}
}
