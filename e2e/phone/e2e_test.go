//go:build e2e

package phone

import (
	"bytes"
	"cmp"
	"context"
	"crypto/sha1"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

// The containers from e2e/run.sh. `e2e/run.sh test` sets the variables.
var (
	prefix = os.Getenv("AGENT_SIGN_E2E_PREFIX")
	subnet = os.Getenv("AGENT_SIGN_E2E_SUBNET")
	vm     = prefix + "-build-vm"
	server = prefix + "-server"
	vmIP   = subnet + ".20"
	// The user on the server: root, or the normal user of contrib/host/60-agent-sign.conf.
	sshUser = cmp.Or(os.Getenv("AGENT_SIGN_E2E_USER"), "root")
)

const agentSock = "/run/agent-sign/agent.sock"

// result is the end of a docker command.
type result struct {
	code int
	out  string
}

// start runs a docker command and returns a channel that gets its result.
func start(t *testing.T, stdin string, args ...string) <-chan result {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Minute)
	c := exec.CommandContext(ctx, "docker", args...)
	c.WaitDelay = 5 * time.Second
	c.Stdin = strings.NewReader(stdin)
	var out bytes.Buffer
	c.Stdout, c.Stderr = &out, &out
	if err := c.Start(); err != nil {
		cancel()
		t.Fatal(err)
	}
	ch := make(chan result, 1)
	go func() {
		defer cancel()
		c.Wait()
		ch <- result{c.ProcessState.ExitCode(), out.String()}
	}()
	return ch
}

// must runs a docker command that has to succeed, and returns its output.
func must(t *testing.T, stdin string, args ...string) string {
	t.Helper()
	r := <-start(t, stdin, args...)
	if r.code != 0 {
		t.Fatalf("docker %s: exit %d\n%s", strings.Join(args, " "), r.code, r.out)
	}
	return r.out
}

// put writes a file in a container.
func put(t *testing.T, container, path, text string) {
	t.Helper()
	must(t, text, "exec", "-i", container, "sh", "-c", "cat > "+path)
}

// asAgent is a command that the agent user runs on the relay machine.
func asAgent(args ...string) []string {
	return append([]string{"exec", "-i", "-u", "agent", "-e", "XDG_RUNTIME_DIR=/run/user/1000", "-e", "SSH_AUTH_SOCK=" + agentSock, vm}, args...)
}

// throughMaster is `ssh server`, which works only while a master is open.
func throughMaster(args ...string) []string {
	return asAgent(append([]string{"ssh", "-F", "/etc/ssh/ssh_config", "-o", "BatchMode=yes", "server"}, args...)...)
}

// perLogin is `ssh server` with the phone's login key, one approval for each login.
func perLogin(args ...string) []string {
	return asAgent(append([]string{"ssh", "-F", "/etc/ssh/ssh_config", "-o", "BatchMode=yes",
		"-o", "IdentityAgent=" + agentSock, "-o", "IdentityFile=/etc/agent-sign/login.pub",
		"-o", "ControlMaster=no", "-o", "ControlPath=none", "server"}, args...)...)
}

// next waits for the one pending request. done ends the wait when the client gives up first.
func next(t *testing.T, p *Phone, done <-chan result) Request {
	t.Helper()
	for end := time.Now().Add(15 * time.Second); time.Now().Before(end); time.Sleep(100 * time.Millisecond) {
		rs, err := p.Pending()
		if err != nil {
			t.Fatal(err)
		}
		if len(rs) > 1 {
			t.Fatalf("%d pending requests, want 1", len(rs))
		}
		if len(rs) == 1 {
			if rs[0].Caller.UID != 1000 || rs[0].Caller.User != "agent" || rs[0].Device != "e2e" {
				t.Fatalf("the request names caller %+v and device %q", rs[0].Caller, rs[0].Device)
			}
			return rs[0]
		}
		select {
		case r := <-done:
			t.Fatalf("the client ended with no request: exit %d\n%s", r.code, r.out)
		default:
		}
	}
	t.Fatal("no request arrived")
	return Request{}
}

func check(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func contains(t *testing.T, text, want string) {
	t.Helper()
	if !strings.Contains(text, want) {
		t.Fatalf("no %q in:\n%s", want, text)
	}
}

// approveLogin checks and approves one login request.
func approveLogin(t *testing.T, p *Phone, r Request) {
	t.Helper()
	sig, user, host, err := p.SignLogin(r)
	check(t, err)
	if user != sshUser {
		t.Fatalf("login as %q, want %s", user, sshUser)
	}
	// The host key in the request is the key of the real server.
	keys := must(t, "", "exec", server, "sh", "-c", "cat /etc/ssh/ssh_host_*_key.pub")
	contains(t, keys, strings.TrimSpace(string(ssh.MarshalAuthorizedKey(host))))
	check(t, p.Approve(r.ID, sig))
}

// TestE2E pairs a phone with the relay, and then approves a login, a certificate, and git
// signatures the way the app does. The parts run in order and share the pairing.
func TestE2E(t *testing.T) {
	if prefix == "" || subnet == "" || os.Getenv("AGENT_SIGN_E2E_URL") == "" {
		t.Fatal("run this with: e2e/run.sh test")
	}
	p, err := New()
	check(t, err)
	pair(t, p)
	for _, part := range []struct {
		name string
		run  func(*testing.T, *Phone)
	}{
		{"Contract", testContract},
		{"Update", testUpdate},
		{"Push", testPush},
		{"Login", testLogin},
		{"DeniedLogin", testDeniedLogin},
		{"UnlockAndHostCap", testUnlockAndHostCap},
		{"OneTimeUnlock", testOneTimeUnlock},
		{"OneTimeCertUsedAgain", testOneTimeCertUsedAgain},
		{"GitSignature", testGitSignature},
		{"PerLoginKeyCap", testPerLoginKeyCap},
		{"OtherUsersAreRefused", testOtherUsersAreRefused},
		{"OwnKeysAreIgnored", testOwnKeysAreIgnored},
		{"RemoveDevice", testRemoveDevice}, // last: it ends the pairing
	} {
		if !t.Run(part.name, func(t *testing.T) { part.run(t, p) }) {
			t.FailNow() // the parts after it would only fail in a less clear way
		}
	}
}

// pair pairs the phone, and installs its keys as contrib/README.md describes.
func pair(t *testing.T, p *Phone) {
	out := must(t, "", "exec", vm, "agent-sign", "pair")
	i := strings.Index(out, "agentsign://")
	if i < 0 {
		t.Fatalf("no pairing link in:\n%s", out)
	}
	relay, code, err := ParseLink(strings.Fields(out[i:])[0])
	check(t, err)
	relay.URL = os.Getenv("AGENT_SIGN_E2E_URL")
	p.Relay = relay
	check(t, p.Pair(code, "e2e"))
	if err := p.Pair(code, "e2e"); err == nil {
		t.Fatal("the pairing code worked twice")
	}

	const opts = "no-agent-forwarding,no-port-forwarding,no-X11-forwarding"
	from := `from="` + vmIP + `",`
	file, mode := "/root/.ssh/authorized_keys", "600"
	if sshUser != "root" {
		file, mode = "/etc/ssh/agent-sign_authorized_keys", "644"
	}
	put(t, server, file, from+opts+" "+p.Line("login")+"\n"+
		`cert-authority,principals="agent-sign-`+relay.Name+`",`+from+opts+" "+p.Line("ssh-ca")+"\n")
	must(t, "", "exec", server, "chmod", mode, file)
	put(t, server, "/etc/agent-sign/ca.fp", ssh.FingerprintSHA256(p.Public("ssh-ca"))+"\n")
	put(t, vm, "/etc/agent-sign/login.pub", p.Line("login")+"\n")
}

// testContract makes each phone call that needs no agent request.
func testContract(t *testing.T, p *Phone) {
	rs, err := p.Pending()
	check(t, err)
	if len(rs) != 0 {
		t.Fatalf("%d pending requests on a new relay", len(rs))
	}
	status := func(want int, method, path, body string, h http.Header) {
		t.Helper()
		var got int
		var b []byte
		var err error
		if h != nil {
			got, b, err = p.Send(method, path, []byte(body), h)
		} else {
			got, b, err = p.Do(method, path, []byte(body))
		}
		check(t, err)
		if got != want {
			t.Fatalf("%s %s: HTTP %d %s, want %d", method, path, got, b, want)
		}
	}
	status(200, "POST", "/v1/token", `{"apns_token":"","apns_env":"development"}`, nil)
	status(200, "POST", "/v1/presence", `{"active":false,"keys":[]}`, nil)
	status(400, "POST", "/v1/presence", `{`, nil)
	status(404, "GET", "/v1/requests/AAAAAAAAAAAAAAAAAAAAAA", "", nil)
	var keys struct{ Keys []string }
	check(t, p.call("POST", "/v1/keys", map[string]any{"keys": p.Lines()}, &keys))
	if got := strings.Join(keys.Keys, ","); got != "git,login,ssh-ca" {
		t.Fatalf("the relay holds the keys %s", got)
	}

	// A call works once, for its own path only, and only with a signature.
	h, err := p.Header("GET", "/v1/requests", nil)
	check(t, err)
	status(401, "GET", "/v1/requests/AAAAAAAAAAAAAAAAAAAAAA", "", h)
	status(200, "GET", "/v1/requests", "", h)
	status(401, "GET", "/v1/requests", "", h)
	status(401, "GET", "/v1/requests", "", http.Header{"X-None": nil})
	// The signature covers the version.
	h, err = p.Header("GET", "/v1/requests", nil)
	check(t, err)
	h.Set("Agent-Sign-Version", "9.9.9+dev")
	status(401, "GET", "/v1/requests", "", h)

	contains(t, must(t, "", "exec", vm, "agent-sign", "devices"), "e2e")
	contains(t, must(t, "", asAgent("ssh-add", "-L")...), p.Line("login"))
}

// testUpdate reads the versions, and starts the updater of the relay machine. The updater there is
// e2e/fake-updater, so only the relay's side of the contract is real.
func testUpdate(t *testing.T, p *Phone) {
	const state = "/run/agent-sign-update/status.json"
	release, commit := os.Getenv("AGENT_SIGN_E2E_RELEASE"), os.Getenv("AGENT_SIGN_E2E_COMMIT")
	st, err := p.Status()
	check(t, err)
	if st.Version != release || st.Commit != commit || st.OS != "linux" || st.Protocol != Protocol || st.Started == 0 {
		t.Fatalf("status %+v", st)
	}
	if len(st.Devices) != 1 || st.Devices[0].Device != "e2e" || st.Devices[0].Version != Version || time.Since(time.Unix(st.Devices[0].Seen, 0)) > time.Minute {
		t.Fatalf("devices %+v", st.Devices)
	}
	if st.Update.Mode != "on" || st.Update.State != "idle" || st.Update.Checked != 0 {
		t.Fatalf("updater %+v", st.Update)
	}
	contains(t, must(t, "", "exec", vm, "agent-sign", "version"), "agent-sign "+release+"+"+commit)
	contains(t, must(t, "", "exec", vm, "agent-sign", "devices"), Version)

	// With updates off, or with no updater, the relay says how to turn them on.
	good := must(t, "", "exec", vm, "cat", state)
	for _, script := range []string{`echo '{"mode":"off","state":"idle"}' > ` + state, "rm " + state} {
		must(t, "", "exec", vm, "sh", "-c", script)
		if _, err := p.Update(); err == nil || !strings.Contains(err.Error(), "HTTP 409") || !strings.Contains(err.Error(), "agent-sign-update enable") {
			t.Fatalf("updates off: %v, want HTTP 409", err)
		}
	}
	put(t, vm, state, good)

	if _, err := p.Update(); err != nil {
		t.Fatal(err)
	}
	wait := func(what string, done func(Status) bool) {
		t.Helper()
		for end := time.Now().Add(10 * time.Second); ; time.Sleep(100 * time.Millisecond) {
			st, err := p.Status()
			check(t, err)
			if done(st) {
				return
			}
			if time.Now().After(end) {
				t.Fatalf("%s: %+v", what, st.Update)
			}
		}
	}
	wait("the updater did not start", func(s Status) bool { return s.Update.State == "checking" })
	wait("the check did not end", func(s Status) bool { return s.Update.State == "idle" && s.Update.Checked != 0 })

	// A second call in 10 minutes gets the present state, and starts nothing.
	st, err = p.Update()
	check(t, err)
	if st.Update.State != "idle" {
		t.Fatalf("updater %+v", st.Update)
	}
	time.Sleep(time.Second)
	if n := must(t, "", "exec", vm, "cat", "/run/agent-sign-update/starts"); n != "start\n" {
		t.Fatalf("starts: %q", n)
	}
	contains(t, must(t, "", "logs", vm), `update: device="e2e" asked for a check`)
	out := must(t, "", "exec", vm, "agent-sign", "status")
	if want := "pending 0\nversion " + release + "+" + commit + "\nupdates on, idle\n"; out != want {
		t.Fatalf("agent-sign status: %q, want %q", out, want)
	}
}

// testPush takes the pushes of one request at the stand-in for Apple, in both environments.
func testPush(t *testing.T, p *Phone) {
	const file, token = "/run/fakeapns/pushes", "feedfacefeedface"
	type push struct {
		Host, Path, Body string
		Header           http.Header
	}
	// pushes waits for n pushes.
	pushes := func(n int) (ps []push) {
		t.Helper()
		for end := time.Now().Add(10 * time.Second); len(ps) < n; time.Sleep(100 * time.Millisecond) {
			if time.Now().After(end) {
				t.Fatalf("%d pushes, want %d", len(ps), n)
			}
			ps = nil
			for line := range strings.Lines(must(t, "", "exec", vm, "cat", file)) {
				var one push
				check(t, json.Unmarshal([]byte(line), &one))
				ps = append(ps, one)
			}
		}
		return ps
	}
	st, err := p.Status()
	check(t, err)
	if want := (Push{Mode: "direct", Topic: "com.example.agentsign", State: "no_address"}); st.Push != want {
		t.Fatalf("push state %+v with no token", st.Push)
	}
	for _, c := range []struct {
		env, host, kid string
		app            App
	}{
		{"production", "api.push.apple.com", "MAINKEY", App{"testflight", "1234.0", 1797465600}},
		{"development", "api.sandbox.push.apple.com", "SANDBOXKEY", App{"xcode", "1235.0", 1797465601}},
	} {
		check(t, p.Banners(token, c.env, c.app))
		put(t, vm, file, "")
		done := start(t, "", perLogin("true")...)
		r := next(t, p, done)
		pushes(1) // an answer stops a push that is still on its way
		check(t, p.Deny(r.ID))
		<-done
		ps := pushes(2)
		if len(ps) != 2 {
			t.Fatalf("%s: %d pushes, want 2", c.env, len(ps))
		}
		for i, op := range []string{"new", "end"} {
			one := ps[i]
			m, err := p.OpenPush(one.Body)
			check(t, err)
			if m.Op != op || m.RID != r.ID || m.Exp != r.Expires {
				t.Fatalf("%s push %+v for request %s, which expires at %d", op, m, r.ID, r.Expires)
			}
			head, _, _ := strings.Cut(strings.TrimPrefix(one.Header.Get("Authorization"), "bearer "), ".")
			jwt, err := base64.RawURLEncoding.DecodeString(head)
			check(t, err)
			contains(t, string(jwt), `"`+c.kid+`"`)
			if one.Host != c.host || one.Path != "/3/device/"+token || one.Header.Get("Apns-Topic") != "com.example.agentsign" {
				t.Fatalf("%s push to %s%s %v", op, one.Host, one.Path, one.Header)
			}
			for _, secret := range []string{r.ID, r.RK, r.Relay} {
				if text := fmt.Sprint(one); strings.Contains(text, secret) {
					t.Fatalf("Apple sees %q in %s", secret, text)
				}
			}
		}
		contains(t, ps[0].Body, `"body":"A request is waiting. Open Agent Sign."`)
		st, err := p.Status()
		check(t, err)
		if st.Push != (Push{Mode: "direct", Topic: "com.example.agentsign", State: "ok"}) || st.Devices[0].App != c.app {
			t.Fatalf("status %+v", st)
		}
	}
	contains(t, must(t, "", "exec", vm, "agent-sign", "health"), "ok")
	logs := must(t, "", "logs", vm) + must(t, "", "exec", vm, "agent-sign", "devices")
	for _, secret := range []string{token, base64.StdEncoding.EncodeToString(p.NotifyKey)} {
		if strings.Contains(logs, secret) {
			t.Fatalf("the relay shows %q", secret)
		}
	}
}

// testLogin does a per-login `ssh server` through the relay: hostbound, with a session bind.
func testLogin(t *testing.T, p *Phone) {
	done := start(t, "", perLogin("echo", "LOGIN-OK", "$(hostname)")...)
	r := next(t, p, done)
	// A signature by another key is refused, and the request stays open.
	wrong, err := ssh.NewSignerFromKey(p.Keys["git"])
	check(t, err)
	bad, err := sign(wrong, r.Data)
	check(t, err)
	if err := p.Approve(r.ID, bad); err == nil || !strings.Contains(err.Error(), "HTTP 400") {
		t.Fatalf("a signature by the wrong key: %v, want HTTP 400", err)
	}
	approveLogin(t, p, r)
	res := <-done
	if res.code != 0 {
		t.Fatalf("exit %d\n%s", res.code, res.out)
	}
	contains(t, res.out, "LOGIN-OK server")
	if err := p.Deny(r.ID); err == nil || !strings.Contains(err.Error(), "HTTP 409") {
		t.Fatalf("a second answer: %v, want HTTP 409", err)
	}
	if r, err := p.Get(r.ID); err != nil || r.State != "approved" {
		t.Fatalf("state %q, %v", r.State, err)
	}
}

func testDeniedLogin(t *testing.T, p *Phone) {
	done := start(t, "", perLogin("echo", "LOGIN-OK")...)
	check(t, p.Deny(next(t, p, done).ID))
	if res := <-done; res.code == 0 || strings.Contains(res.out, "LOGIN-OK") {
		t.Fatalf("a denied login: exit %d\n%s", res.code, res.out)
	}
}

// runCap runs the server's session cap once.
func runCap(t *testing.T, args ...string) string {
	t.Helper()
	return must(t, "", append([]string{"exec", server, "/usr/local/sbin/agent-sign-session-cap"}, args...)...)
}

// unlock runs agent-sign-unlock and approves its certificate.
func unlock(t *testing.T, p *Phone, life time.Duration, once bool) (out string, until int64) {
	t.Helper()
	done := start(t, "", asAgent("agent-sign-unlock")...)
	r := next(t, p, done)
	cert, until, err := p.SignCert(r, life, once)
	check(t, err)
	check(t, p.Approve(r.ID, cert))
	res := <-done
	if res.code != 0 {
		t.Fatalf("agent-sign-unlock: exit %d\n%s", res.code, res.out)
	}
	return res.out, until
}

// mustEnd checks that the server ended a busy session, and that no master is left.
func mustEnd(t *testing.T, busy <-chan result) {
	t.Helper()
	select {
	case res := <-busy:
		if res.code == 0 {
			t.Fatal("the busy session ended by itself")
		}
	case <-time.After(20 * time.Second):
		t.Fatal("the cap did not end the busy session")
	}
	if res := <-start(t, "", throughMaster("echo", "STILL-OPEN")...); res.code == 0 {
		t.Fatalf("the master is still open:\n%s", res.out)
	}
}

// testUnlockAndHostCap opens a master with a short certificate. The server's cap reads the end
// time from sshd's own log line, keeps the session until then, and then ends it.
func testUnlockAndHostCap(t *testing.T, p *Phone) {
	// Shorter than the card offers, so the test does not wait 15 minutes.
	out, until := unlock(t, p, 25*time.Second, false)
	contains(t, out, "Unlocked until")
	contains(t, must(t, "", throughMaster("echo", "VIA-MASTER")...), "VIA-MASTER")
	// A busy master does not close by its own idle timer. Only the server's cap can end it.
	busy := start(t, "", throughMaster("sleep", "100")...)
	time.Sleep(time.Second)
	keep := runCap(t)
	contains(t, keep, "keep: "+vmIP+":")
	contains(t, keep, " until ")
	time.Sleep(time.Until(time.Unix(until+2, 0)))
	contains(t, runCap(t), "certificate window ended")
	mustEnd(t, busy)
}

// testOneTimeUnlock opens a master with a one-time certificate. Its session may outlive the
// certificate, but not the server's cap for it (5 seconds here).
func testOneTimeUnlock(t *testing.T, p *Phone) {
	out, _ := unlock(t, p, 2*time.Minute, true)
	contains(t, out, "Unlocked for one session")
	busy := start(t, "", throughMaster("sleep", "100")...)
	time.Sleep(time.Second)
	contains(t, runCap(t), "keep: "+vmIP+":")
	// MAX_AGE keeps its hours, so only ONCE_MAX can end the session here.
	conf := "/etc/agent-sign/session-cap-once.conf"
	must(t, "", "exec", server, "sh", "-c",
		"{ cat /etc/agent-sign/session-cap.conf; echo ONCE_MAX=5; } > "+conf)
	time.Sleep(6 * time.Second)
	contains(t, runCap(t, "-c", conf), "certificate window ended")
	mustEnd(t, busy)
}

// testOneTimeCertUsedAgain opens two connections with one one-time certificate. The server's cap
// keeps the first and ends the second.
func testOneTimeCertUsedAgain(t *testing.T, p *Phone) {
	const key = "/run/user/1000/once"
	must(t, "", asAgent("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", key)...)
	done := start(t, "", asAgent("agent-sign", "cert", "-key", "ssh-ca", "-in", key+".pub", "-out", key+"-cert.pub", "-sock", agentSock)...)
	r := next(t, p, done)
	cert, _, err := p.SignCert(r, 2*time.Minute, true)
	check(t, err)
	check(t, p.Approve(r.ID, cert))
	if res := <-done; res.code != 0 {
		t.Fatalf("agent-sign cert: exit %d\n%s", res.code, res.out)
	}
	// Each connection prints its client port, "<ip> <port> <ip> <port>", into its own file.
	connect := func(name string) (busy <-chan result, port string) {
		busy = start(t, "", asAgent("ssh", "-F", "/etc/ssh/ssh_config", "-o", "BatchMode=yes",
			"-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "IdentityAgent=none", "-o", "IdentitiesOnly=yes",
			"-o", "IdentityFile="+key, "-o", "CertificateFile="+key+"-cert.pub", "server",
			`echo "$SSH_CONNECTION" > /tmp/`+name+`; sleep 100`)...)
		time.Sleep(2 * time.Second)
		f := strings.Fields(must(t, "", "exec", server, "cat", "/tmp/"+name))
		if len(f) != 4 {
			t.Fatalf("SSH_CONNECTION is %q", f)
		}
		return busy, f[1]
	}
	first, port1 := connect("once-1")
	second, port2 := connect("once-2")
	out := runCap(t)
	contains(t, out, "keep: "+vmIP+":"+port1+" ")
	contains(t, out, "ending: "+vmIP+":"+port2+" ")
	contains(t, out, "one-time certificate used again")
	mustEnd(t, second)
	select {
	case res := <-first:
		t.Fatalf("the cap ended the first connection too: exit %d\n%s", res.code, res.out)
	default:
	}
	must(t, "", "exec", server, "pkill", "-f", "^sleep 100$")
	<-first
}

// testGitSignature commits with agent-sign-git, alone and with agent-sign.prefer (every device at
// once), and lets git verify each commit.
func testGitSignature(t *testing.T, p *Phone) {
	for _, prefer := range []string{"", "yk-git,git"} {
		t.Run("prefer="+prefer, func(t *testing.T) {
			script := `set -e
cd "$(mktemp -d)" && mkdir repo && git init -q repo && cd repo
git config user.name 'E2E Test' && git config user.email e2e@example.com
git config gpg.format ssh && git config gpg.ssh.program /usr/local/bin/agent-sign-git
git config user.signingkey 'key::` + p.Line("git") + `'
[ -z '` + prefer + `' ] || git config agent-sign.prefer '` + prefer + `'
git remote add origin 'https://e2e-token@github.com/acme/widgets.git'
echo hi > f && git add f
git commit -q -S -m 'Signed through the phone'
echo 'e2e@example.com namespaces="git" ` + p.Line("git") + `' > ../allowed
git -c gpg.ssh.allowedSignersFile=../allowed log -1 --format='%G? %s'
echo "tree $(git rev-parse HEAD^{tree}) blob $(git rev-parse HEAD:f)"
`
			done := start(t, script, asAgent("sh")...)
			r := next(t, p, done)
			sig, err := p.SignGit(r)
			check(t, err)
			contains(t, string(r.Payload), "\n\nSigned through the phone\n")
			if r.Remote != "https://github.com/acme/widgets.git" {
				t.Fatalf("remote %q, want it without the token", r.Remote)
			}
			check(t, p.Approve(r.ID, sig))
			res := <-done
			if res.code != 0 {
				t.Fatalf("exit %d\n%s", res.code, res.out)
			}
			contains(t, res.out, "G Signed through the phone")
			// The first commit needs one object: its tree, with the one file.
			sum := sha1.Sum(r.Objects)
			contains(t, string(r.Payload), "tree "+hex.EncodeToString(sum[:])+"\n")
			blob, ok := bytes.CutPrefix(r.Objects, []byte("tree 29\x00100644 f\x00"))
			if !ok {
				t.Fatalf("objects %q", r.Objects)
			}
			contains(t, res.out, fmt.Sprintf("tree %x blob %x", sum, blob))
		})
	}
}

// testPerLoginKeyCap sets the optional short cap for the per-login key (5 seconds here).
func testPerLoginKeyCap(t *testing.T, p *Phone) {
	put(t, server, "/etc/agent-sign/login.fp", ssh.FingerprintSHA256(p.Public("login"))+"\n")
	conf := "/etc/agent-sign/session-cap-login.conf"
	must(t, "", "exec", server, "sh", "-c",
		"{ cat /etc/agent-sign/session-cap.conf; echo LOGIN_FP_FILE=/etc/agent-sign/login.fp; echo LOGIN_MAX=5; } > "+conf)
	busy := start(t, "", perLogin("sleep", "100")...)
	approveLogin(t, p, next(t, p, busy))
	time.Sleep(2 * time.Second)
	contains(t, runCap(t, "-c", conf), "keep: "+vmIP+":")
	time.Sleep(5 * time.Second)
	contains(t, runCap(t, "-c", conf), "per-login key cap")
	mustEnd(t, busy)
}

// testOtherUsersAreRefused checks that a user outside the agent-sign group cannot reach the relay.
func testOtherUsersAreRefused(t *testing.T, _ *Phone) {
	must(t, "", "exec", vm, "useradd", "-M", "outsider")
	res := <-start(t, "", "exec", "-u", "outsider", "-e", "SSH_AUTH_SOCK="+agentSock, vm, "ssh-add", "-L")
	if res.code == 0 {
		t.Fatalf("a user outside the group lists the keys:\n%s", res.out)
	}
	contains(t, strings.ToLower(res.out), "permission denied")
}

// testOwnKeysAreIgnored checks that a session of the normal user cannot give itself access that
// lasts: a key in ~/.ssh/authorized_keys opens nothing.
func testOwnKeysAreIgnored(t *testing.T, _ *Phone) {
	if sshUser == "root" {
		return // root can change every file on the server
	}
	const key = "/run/user/1000/own"
	must(t, "", asAgent("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", key)...)
	pub := must(t, "", asAgent("cat", key+".pub")...)
	must(t, pub, "exec", "-i", "-u", sshUser, server, "sh", "-c",
		"umask 077; mkdir -p ~/.ssh && cat > ~/.ssh/authorized_keys && test -s /home/"+sshUser+"/.ssh/authorized_keys")
	res := <-start(t, "", asAgent("ssh", "-F", "/etc/ssh/ssh_config", "-o", "ControlPath=none", "-o", "IdentityFile="+key, "server", "true")...)
	if res.code == 0 {
		t.Fatal("a key that the user added itself logs in")
	}
	contains(t, res.out, "Permission denied")
}

// testRemoveDevice removes the phone with its own signed call.
func testRemoveDevice(t *testing.T, p *Phone) {
	status, b, err := p.Do("DELETE", "/v1/device", nil)
	check(t, err)
	if status != 200 {
		t.Fatalf("HTTP %d %s", status, b)
	}
	if status, _, err := p.Do("GET", "/v1/requests", nil); err != nil || status != 401 {
		t.Fatalf("a call after the removal: HTTP %d, %v, want 401", status, err)
	}
	if res := <-start(t, "", asAgent("ssh-add", "-L")...); strings.Contains(res.out, "ecdsa-sha2") {
		t.Fatalf("the agent still lists keys:\n%s", res.out)
	}
}
