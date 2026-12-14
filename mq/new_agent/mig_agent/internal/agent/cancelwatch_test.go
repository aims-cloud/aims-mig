package agent

import (
	"context"
	"encoding/json"
	"errors"
	"sync"
	"testing"
	"time"

	"mig-agent/internal/mqclient"
)

func msg(id, seq int64, kind, request string, payload any) mqclient.Message {
	m := mqclient.Message{CommandID: id, Seq: seq, Kind: kind, Request: request}
	if payload != nil {
		b, err := json.Marshal(payload)
		if err != nil {
			panic(err)
		}
		m.Payload = b
	}
	return m
}

func TestMatchesCancel(t *testing.T) {
	running := msg(10, 5, "backup.start", "mig-aaa", nil)

	cases := []struct {
		name string
		m    mqclient.Message
		want bool
	}{
		{"target_command_id 가 맞으면 짝이다",
			msg(11, 6, "backup.cancel", "mig-zzz", map[string]int64{"target_command_id": 10}), true},
		{"target_command_id 가 다르면 아니다",
			msg(11, 6, "backup.cancel", "mig-aaa", map[string]int64{"target_command_id": 99}), false},
		{"payload 가 없으면 request id 로 짝짓는다",
			msg(11, 6, "backup.cancel", "mig-aaa", nil), true},
		{"request id 가 다르면 아니다",
			msg(11, 6, "backup.cancel", "mig-bbb", nil), false},
		{"취소가 아닌 kind 는 아니다",
			msg(11, 6, "recovery.start", "mig-aaa", nil), false},
		{"자기 자신은 아니다",
			msg(10, 5, "backup.cancel", "mig-aaa", nil), false},
		{"request id 가 비어 있으면 짝짓지 않는다",
			msg(11, 6, "backup.cancel", "", nil), false},
		// **깨진 payload 가 짝을 막아서는 안 된다.** 보내는 쪽이 잘못 만든 문서 하나로
		// 취소가 조용히 무시되면, 사용자는 정지시켰다고 믿는데 프로그램은 계속 돈다 —
		// 이 기능이 닫으려는 바로 그 상태다.
		{"payload 가 JSON 이 아니면 request id 로 떨어진다",
			mqclient.Message{CommandID: 11, Seq: 6, Kind: "backup.cancel",
				Request: "mig-aaa", Payload: []byte("{")}, true},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if got := matchesCancel(c.m, running); got != c.want {
				t.Fatalf("matchesCancel = %v, want %v", got, c.want)
			}
		})
	}
}

func TestCancellable(t *testing.T) {
	has := func(k string) bool { return k == "backup.cancel" }
	cases := []struct {
		kind string
		want bool
	}{
		{"backup.start", true},
		{"recovery.start", false}, // 짝이 설정에 없다
		{"backup.cancel", false},  // 취소에는 취소가 없다
		{"recoveryready", false},  // `.start` 가 아니다
		{"", false},
	}
	for _, c := range cases {
		if got := Cancellable(c.kind, has); got != c.want {
			t.Fatalf("Cancellable(%q) = %v, want %v", c.kind, got, c.want)
		}
	}
}

type fakePeeker struct {
	mu    sync.Mutex
	calls int
	after []int64
	out   [][]mqclient.Message
	err   error
}

func (f *fakePeeker) Peek(_ context.Context, after int64, _ int) (*mqclient.InboxResult, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls++
	f.after = append(f.after, after)
	if f.err != nil {
		return nil, f.err
	}
	if len(f.out) == 0 {
		return &mqclient.InboxResult{}, nil
	}
	next := f.out[0]
	f.out = f.out[1:]
	return &mqclient.InboxResult{Messages: next}, nil
}

func (f *fakePeeker) count() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.calls
}

func TestWatchProcessesTheCancelOnce(t *testing.T) {
	running := msg(10, 5, "backup.start", "mig-aaa", nil)
	cancel := msg(11, 6, "backup.cancel", "mig-aaa", nil)

	f := &fakePeeker{out: [][]mqclient.Message{
		{running},         // 1차: 돌고 있는 것만 보인다
		{running, cancel}, // 2차: 취소가 들어왔다
	}}
	var got []mqclient.Message
	w := &CancelWatch{
		Client:   f,
		Interval: time.Millisecond,
		Process:  func(_ context.Context, m mqclient.Message) { got = append(got, m) },
	}
	w.Watch(context.Background(), 4, running)

	if len(got) != 1 {
		t.Fatalf("처리된 명령 %d건, 1건이어야 한다: %+v", len(got), got)
	}
	if got[0].CommandID != 11 {
		t.Fatalf("처리한 것이 %d, 11 이어야 한다", got[0].CommandID)
	}
	// **커서를 그대로 넘긴다.** 돌고 있는 명령은 아직 ack 되지 않았으므로 커서는
	// 그보다 앞에 있고, peek 은 그 자리에서 봐야 취소를 볼 수 있다.
	if f.after[0] != 4 {
		t.Fatalf("peek 에 넘긴 커서가 %d, 4 여야 한다", f.after[0])
	}
}

func TestWatchStopsWithTheContext(t *testing.T) {
	running := msg(10, 5, "backup.start", "mig-aaa", nil)
	f := &fakePeeker{}
	w := &CancelWatch{Client: f, Interval: time.Millisecond,
		Process: func(context.Context, mqclient.Message) { t.Fatal("취소가 없는데 처리했다") }}

	ctx, stop := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { defer close(done); w.Watch(ctx, 4, running) }()
	time.Sleep(20 * time.Millisecond)
	stop()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("ctx 를 끊었는데 감시가 끝나지 않았다")
	}
}

// 조회가 실패해도 감시는 계속 돈다. 한 번 실패하면 멈추는 구현이면 **그 뒤에 온
// 취소를 영원히 놓친다** — 프로그램이 도는 내내 한 번도 안 볼 수 있다.
func TestWatchKeepsGoingAfterAPeekError(t *testing.T) {
	running := msg(10, 5, "backup.start", "mig-aaa", nil)
	f := &fakePeeker{err: errors.New("연결 실패")}
	w := &CancelWatch{Client: f, Interval: time.Millisecond,
		Process: func(context.Context, mqclient.Message) {}}

	ctx, stop := context.WithTimeout(context.Background(), 60*time.Millisecond)
	defer stop()
	w.Watch(ctx, 4, running)

	if n := f.count(); n < 3 {
		t.Fatalf("조회 %d번, 실패 뒤에도 여러 번 시도해야 한다", n)
	}
}

func TestWatchIsSafeWhenNotConfigured(t *testing.T) {
	// nil 수신자·빈 구조체로도 죽지 않아야 한다 — 설정으로 끌 수 있는 기능이다.
	var w *CancelWatch
	w.Watch(context.Background(), 0, mqclient.Message{})
	(&CancelWatch{}).Watch(context.Background(), 0, mqclient.Message{})
}
