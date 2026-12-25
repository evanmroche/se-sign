package server

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/sshwire"
)

// signAnyMsg builds a sign-any@agent-sign.evanmroche.com message.
func signAnyMsg(list string, data []byte) []byte {
	msg := sshwire.AppendString([]byte{agentExtension}, []byte(extSignAny))
	msg = sshwire.AppendString(msg, []byte(list))
	msg = sshwire.AppendString(msg, data)
	return sshwire.AppendUint32(msg, 0)
}

// asyncSignAny sends sign-any on its own connection and returns the reply later.
func (h *harness) asyncSignAny(list string, data []byte) chan []byte {
	ch := make(chan []byte, 1)
	go func() { ch <- h.rawAgentWait(signAnyMsg(list, data), 10*time.Second) }()
	return ch
}

func waitReply(t *testing.T, ch chan []byte) []byte {
	t.Helper()
	select {
	case b := <-ch:
		return b
	case <-time.After(8 * time.Second):
		t.Fatal("no sign-any reply")
	}
	return nil
}

// parseSignAny reads SUCCESS, name, blob, signature.
func parseSignAny(t *testing.T, b []byte) (string, []byte, []byte) {
	t.Helper()
	if len(b) == 0 || b[0] != agentSuccess {
		t.Fatalf("sign-any reply %x", b)
	}
	r := sshwire.NewReader(b[1:])
	name, blob, sig := r.String(), r.String(), r.String()
	if err := r.Done(); err != nil {
		t.Fatalf("sign-any reply: %v", err)
	}
	return string(name), blob, sig
}

func TestSignAnyFirstApprovalWins(t *testing.T) {
	h, phone, desk := pairTwo(t)
	fp := &fakePusher{ch: make(chan string, 4)}
	h.s.Push = fp
	payload := []byte("tree 1\nauthor A <a@b> 1 +0000\n\nRace\n")
	if b := h.rawAgent(append(sshwire.AppendString([]byte{agentExtension}, []byte(extPayload)), sshwire.AppendString(nil, payload)...)); !bytes.Equal(b, success) {
		t.Fatalf("payload: %x", b)
	}
	data := sshsigData(payload)
	ch := h.asyncSignAny("yk-git,git", data)
	rd := h.waitPendingAs(desk)
	rp := h.waitPendingAs(phone)
	if rd.Key != "yk-git" || rp.Key != "git" || rd.Data != rp.Data || rd.Payload == nil || rp.Payload == nil {
		t.Fatalf("requests: %+v %+v", rd, rp)
	}
	if strings.Join(rd.Others, ",") != "iphone" || strings.Join(rp.Others, ",") != "desk" {
		t.Fatalf("others: %v %v", rd.Others, rp.Others)
	}
	// Nobody reported presence, so the phone's push goes at once.
	if !pushFor(fp, rp.ID, 2*time.Second) {
		t.Fatal("no push")
	}
	// The phone approves first.
	if st, b := h.answerAs(phone, rp.ID, true, sigBlob(t, phone.keys["git"], data)); st != 200 {
		t.Fatalf("phone answer: %d %s", st, b)
	}
	name, blob, sig := parseSignAny(t, waitReply(t, ch))
	if name != "git" || !bytes.Equal(blob, phone.pub("git").Marshal()) {
		t.Fatalf("winner %q", name)
	}
	s, err := parseSignature(sig)
	if err != nil || phone.pub("git").Verify(data, s) != nil {
		t.Fatal("bad signature in the reply")
	}
	// The desk's request ended, and saying so; a late desk approval gets 409.
	d := h.getAs(desk, rd.ID)
	if d.State != StateFailed || d.Result == nil || *d.Result != "approved on iphone" {
		t.Fatalf("desk request after: %+v", d)
	}
	if st, _ := h.answerAs(desk, rd.ID, true, sigBlob(t, desk.keys["yk-git"], data)); st != 409 {
		t.Fatalf("late answer: %d", st)
	}
	if len(h.pendingAs(desk)) != 0 || len(h.pendingAs(phone)) != 0 {
		t.Fatal("still pending")
	}
	// The phone's banner is cleared now that the request has ended.
	if !pushFor(fp, "clear development abcd "+rp.ID, 2*time.Second) {
		t.Fatal("no clear push for the phone")
	}
}

func TestClearPushOnlyForBannersSent(t *testing.T) {
	h, phone, desk := pairTwo(t)
	h.s.escalateAfter = 2 * time.Second
	fp := &fakePusher{ch: make(chan string, 16)}
	h.s.Push = fp
	desk.token = ""
	h.mustPair(desk) // the real desk has no push token
	if st, _ := h.presenceAs(desk, `{"active":true,"keys":["yk-git","yk-login","mac-git"]}`); st != 200 {
		t.Fatal("report")
	}
	data := sshsigData([]byte("c"))
	ch := h.asyncSignAny("yk-git,git", data)
	rd := h.waitPendingAs(desk)
	rp := h.waitPendingAs(phone)
	h.answerAs(desk, rd.ID, true, sigBlob(t, desk.keys["yk-git"], data))
	waitReply(t, ch)
	// The phone never got a banner, so it gets no clear push either.
	if pushFor(fp, rp.ID, 2500*time.Millisecond) {
		t.Fatal("a push for the phone")
	}
}

func TestClearPushOnExpiry(t *testing.T) {
	h, phone, _ := pairTwo(t)
	h.s.Timeout = 300 * time.Millisecond
	fp := &fakePusher{ch: make(chan string, 16)}
	h.s.Push = fp
	ch := h.asyncSignAny("git", sshsigData([]byte("e")))
	rp := h.waitPendingAs(phone)
	if b := waitReply(t, ch); !bytes.Equal(b, []byte{agentExtensionFailure}) {
		t.Fatalf("reply %x", b)
	}
	if !pushFor(fp, "clear development abcd "+rp.ID, 2*time.Second) {
		t.Fatal("no clear push after expiry")
	}
}

func TestSignAnyDenyEndsAll(t *testing.T) {
	h, phone, desk := pairTwo(t)
	data := sshsigData([]byte("x"))
	ch := h.asyncSignAny("yk-git,git", data)
	rd := h.waitPendingAs(desk)
	rp := h.waitPendingAs(phone)
	if st, _ := h.answerAs(desk, rd.ID, false, ""); st != 200 {
		t.Fatal("deny")
	}
	if b := waitReply(t, ch); !bytes.Equal(b, []byte{agentExtensionFailure}) {
		t.Fatalf("deny reply %x", b)
	}
	p := h.getAs(phone, rp.ID)
	if p.State != StateFailed || *p.Result != "denied on desk" {
		t.Fatalf("phone after deny: %+v", p)
	}
}

func TestSignAnyEscalatesFromTheActiveDesk(t *testing.T) {
	h, phone, desk := pairTwo(t)
	h.s.escalateAfter = 1500 * time.Millisecond // Long, for a busy machine.
	fp := &fakePusher{ch: make(chan string, 4)}
	h.s.Push = fp
	if st, _ := h.presenceAs(desk, `{"active":true,"keys":["yk-git","yk-login","mac-git"]}`); st != 200 {
		t.Fatal("report")
	}
	data := sshsigData([]byte("y"))
	ch := h.asyncSignAny("yk-git,git", data)
	rd := h.waitPendingAs(desk)
	rp := h.waitPendingAs(phone)
	// The desk is active, so the phone's push waits. (The desk itself may get one at once.)
	phonePush := func(wait time.Duration) bool { return pushFor(fp, rp.ID, wait) }
	if phonePush(200 * time.Millisecond) {
		t.Fatal("early push to the phone")
	}
	if !phonePush(10 * time.Second) {
		t.Fatal("no push after the delay")
	}
	if st, _ := h.answerAs(desk, rd.ID, true, sigBlob(t, desk.keys["yk-git"], data)); st != 200 {
		t.Fatal("desk answer")
	}
	if name, _, _ := parseSignAny(t, waitReply(t, ch)); name != "yk-git" {
		t.Fatalf("winner %q", name)
	}

	// Approved at the desk before the delay: the phone gets no push at all.
	ch = h.asyncSignAny("yk-git,git", data)
	rd = h.waitPendingAs(desk)
	if st, _ := h.answerAs(desk, rd.ID, true, sigBlob(t, desk.keys["yk-git"], data)); st != 200 {
		t.Fatal("desk answer 2")
	}
	waitReply(t, ch)
	rp = h.getAs(phone, rp.ID) // keep the old id out of the way
	for end := time.After(h.s.escalateAfter + 500*time.Millisecond); ; {
		select {
		case got := <-fp.ch:
			if !strings.Contains(got, rd.ID) && !strings.HasPrefix(got, "clear ") {
				t.Fatalf("push after the desk approved: %q", got)
			}
			continue
		case <-end:
		}
		break
	}
}

func TestSignAnySkipsAKeyThatCannotSign(t *testing.T) {
	h, phone, desk := pairTwo(t)
	// The YubiKey is out: the fresh report does not list yk-git.
	if st, _ := h.presenceAs(desk, `{"active":true,"keys":["mac-git"]}`); st != 200 {
		t.Fatal("report")
	}
	data := sshsigData([]byte("z"))
	ch := h.asyncSignAny("yk-git,git", data)
	rp := h.waitPendingAs(phone)
	if len(rp.Others) != 0 || len(h.pendingAs(desk)) != 0 {
		t.Fatalf("desk asked: %+v", rp)
	}
	h.answerAs(phone, rp.ID, true, sigBlob(t, phone.keys["git"], data))
	if name, _, _ := parseSignAny(t, waitReply(t, ch)); name != "git" {
		t.Fatalf("winner %q", name)
	}
}

func TestSignAnyRefusals(t *testing.T) {
	h, _, _ := pairTwo(t)
	// Not an sshsig blob, no valid candidate, bad contents: FAILURE, no request.
	for name, msg := range map[string][]byte{
		"login data":   signAnyMsg("yk-git,git", []byte("not sshsig")),
		"unknown keys": signAnyMsg("nope,other", sshsigData([]byte("a"))),
		"empty list":   signAnyMsg("", sshsigData([]byte("a"))),
		"trailing":     append(signAnyMsg("git", sshsigData([]byte("a"))), 0),
	} {
		if b := h.rawAgent(msg); !bytes.Equal(b, failure) {
			t.Errorf("%s: %x", name, b)
		}
	}
}

func TestSignAnyCountsOncePerUID(t *testing.T) {
	h, phone, _ := pairTwo(t)
	data := sshsigData([]byte("w"))
	var chs []chan []byte
	for i := 0; i < maxPendingPerUID; i++ {
		chs = append(chs, h.asyncSignAny("yk-git,git", data))
	}
	deadline := time.Now().Add(3 * time.Second)
	for len(h.pendingAs(phone)) < maxPendingPerUID && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if n := len(h.pendingAs(phone)); n != maxPendingPerUID {
		t.Fatalf("pending on the phone: %d", n)
	}
	// One more is refused: three groups of two count as three.
	if b := h.rawAgent(signAnyMsg("yk-git,git", data)); !bytes.Equal(b, failure) {
		t.Fatalf("fourth: %x\n%s", b, h.logs.String())
	}
	for _, r := range h.pendingAs(phone) {
		h.answerAs(phone, r.ID, false, "")
	}
	for _, ch := range chs {
		waitReply(t, ch)
	}
}

func (h *harness) getAs(d *signer, id string) Request {
	h.t.Helper()
	st, b := h.doAs(d, "GET", "/v1/requests/"+id, nil)
	if st != 200 {
		h.t.Fatalf("get as %s: %d %s", d.name, st, b)
	}
	var r Request
	if err := json.Unmarshal(b, &r); err != nil {
		h.t.Fatal(err)
	}
	return r
}

// pushFor reports whether a push for request id arrives within wait. Other pushes are dropped.
func pushFor(fp *fakePusher, id string, wait time.Duration) bool {
	end := time.After(wait)
	for {
		select {
		case got := <-fp.ch:
			if strings.Contains(got, id) {
				return true
			}
		case <-end:
			return false
		}
	}
}

// The limits of the candidate list, the same for sign-any and cert-any. A name that breaks the
// pattern is skipped, and a list that breaks a limit makes no request, also with a good name in it.
func TestCandidateListLimits(t *testing.T) {
	h, phone, desk := pairTwo(t)
	calls := map[string]func(list string) []byte{
		"sign-any": func(list string) []byte { return signAnyMsg(list, sshsigData([]byte("x"))) },
		"cert-any": func(list string) []byte { return certAnyMsg(list, ed25519Pub(t).Marshal()) },
	}
	long := strings.Repeat("a", 32)
	eight := "git" + strings.Repeat(","+long, 7)
	for call, msg := range calls {
		refused := func(what string, m []byte, why string) {
			t.Helper()
			n := strings.Count(h.logs.String(), why)
			if b := h.rawAgent(m); !bytes.Equal(b, failure) {
				t.Errorf("%s: %s: %x", call, what, b)
			}
			if strings.Count(h.logs.String(), why) != n+1 {
				t.Errorf("%s: %s: no line with %q", call, what, why)
			}
			if len(h.pendingAs(phone))+len(h.pendingAs(desk)) != 0 {
				t.Errorf("%s: %s: made a request", call, what)
			}
		}
		refused("9 names", msg("git,a,b,c,d,e,f,g,h"), "too many candidates")
		refused("a long list", msg("git,"+strings.Repeat("a", maxNameList-3)), "bad "+call+" request")
		refused("no list", msg(""), "bad "+call+" request")
		refused("trailing bytes", append(msg("git"), 0), "bad "+call+" request")
		refused("only bad names", msg(",GIT,git ,"+long+"a"), "no candidate key can sign now")
		for _, list := range []string{eight, "a,,git,", long + "a,git"} {
			ch := make(chan []byte, 1)
			go func() { ch <- h.rawAgent(msg(list)) }()
			r := h.waitPendingAs(phone)
			if r.Key != "git" {
				t.Errorf("%s: %s: asked for %q", call, list, r.Key)
			}
			if st, b := h.answerAs(phone, r.ID, false, ""); st != 200 {
				t.Fatalf("deny: %d %s", st, b)
			}
			waitReply(t, ch)
		}
	}
}
