package main

import (
	"bytes"
	"crypto/sha1"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/sshwire"
)

// repo is a real git repo. The test runs in it.
type repo struct {
	*testing.T
	dir string
}

func newRepo(t *testing.T, format string) repo {
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("no git")
	}
	for _, e := range append(noGitConfig, "GIT_AUTHOR_NAME=A", "GIT_AUTHOR_EMAIL=a@b", "GIT_COMMITTER_NAME=A", "GIT_COMMITTER_EMAIL=a@b") {
		k, v, _ := strings.Cut(e, "=")
		t.Setenv(k, v)
	}
	r := repo{t, t.TempDir()}
	r.git("init", "-q", "--object-format="+format)
	t.Chdir(r.dir)
	return r
}

func (r repo) git(args ...string) string {
	r.Helper()
	c := exec.Command("git", args...)
	c.Dir = r.dir
	out, err := c.CombinedOutput()
	if err != nil {
		r.Fatalf("git %v: %v %s", args, err, out)
	}
	return strings.TrimSpace(string(out))
}

func (r repo) write(name, text string) {
	r.Helper()
	p := filepath.Join(r.dir, name)
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		r.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(text), 0o644); err != nil {
		r.Fatal(err)
	}
}

// commit commits everything, and returns the payload that git signs: the commit object.
func (r repo) commit() []byte {
	r.Helper()
	r.git("add", "-A")
	r.git("commit", "-q", "--allow-empty", "-m", "x")
	return r.head()
}

func (r repo) head() []byte {
	r.Helper()
	c := exec.Command("git", "cat-file", "commit", "HEAD")
	c.Dir = r.dir
	out, err := c.Output()
	if err != nil {
		r.Fatal(err)
	}
	return out
}

// ids splits objects as the device does, and returns the hash of each one, sorted.
func (r repo) ids(objects []byte) []string {
	r.Helper()
	var ids []string
	for len(objects) > 0 {
		head, rest, ok := bytes.Cut(objects, []byte{0})
		_, size, _ := strings.Cut(string(head), " ")
		n, err := strconv.Atoi(size)
		if !ok || err != nil || n > len(rest) {
			r.Fatalf("bad object %q", head)
		}
		o := objects[:len(head)+1+n]
		if len(r.git("rev-parse", "HEAD")) == 64 {
			h := sha256.Sum256(o)
			ids = append(ids, hex.EncodeToString(h[:]))
		} else {
			h := sha1.Sum(o)
			ids = append(ids, hex.EncodeToString(h[:]))
		}
		objects = rest[n:]
	}
	slices.Sort(ids)
	return ids
}

// wanted asks git for the objects that HEAD needs: the first parent, and each tree that differs.
func (r repo) wanted() []string {
	r.Helper()
	parent, old := "", ""
	if len(strings.Fields(r.git("rev-list", "--parents", "-n", "1", "HEAD"))) > 1 {
		parent = r.git("rev-parse", "HEAD^1")
		old = r.git("rev-parse", "HEAD^1^{tree}")
	} else {
		old = r.git("hash-object", "-t", "tree", "/dev/null")
	}
	want := map[string]bool{}
	if parent != "" {
		want[parent] = true
	}
	if tree := r.git("rev-parse", "HEAD^{tree}"); tree != old {
		want[tree] = true
		if parent != "" {
			want[old] = true
		}
		// ":<old mode> <new mode> <old id> <new id> <status>\t<path>". With -t, folders are there too.
		for _, l := range strings.Split(r.git("diff-tree", "-r", "-t", "--no-renames", "--no-abbrev", old, tree), "\n") {
			f := strings.Fields(l)
			if len(f) < 4 {
				continue
			}
			if f[0] == ":040000" {
				want[f[2]] = true
			}
			if f[1] == "040000" {
				want[f[3]] = true
			}
		}
	}
	var out []string
	for id := range want {
		out = append(out, id)
	}
	slices.Sort(out)
	return out
}

func (r repo) check(name string, payload []byte) {
	r.Helper()
	if got, want := r.ids(commitObjects(payload)), r.wanted(); !slices.Equal(got, want) {
		r.Errorf("%s: objects\n%v, want\n%v", name, got, want)
	}
}

// The objects are exactly those that git itself needs to compare the commit with its first parent.
func TestCommitObjects(t *testing.T) {
	for _, format := range []string{"sha1", "sha256"} {
		t.Run(format, func(t *testing.T) {
			r := newRepo(t, format)
			r.write("a.txt", "1")
			r.write("same/deep/x", "1")
			r.write("dir/sub/one", "1")
			r.write("dir/two", "1")
			r.check("root commit", r.commit())
			r.write("dir/sub/one", "2")
			r.write("dir-2", "sorts between dir and dir/")
			r.check("a change", r.commit())
			r.check("an empty commit", r.commit())
			r.write("new/a/b/c", "1")
			r.write("new/copy/b/c", "1") // new/a and new/copy are one object
			r.check("a new folder", r.commit())
			r.git("rm", "-rq", "new", "a.txt")
			r.write("a.txt/now/a folder", "1")
			r.check("a folder that goes, and a file that becomes a folder", r.commit())
			os.Chmod(filepath.Join(r.dir, "dir/two"), 0o755)
			os.Symlink("two", filepath.Join(r.dir, "dir/link"))
			r.git("add", "-A")
			r.git("update-index", "--add", "--cacheinfo", "160000,"+r.git("rev-parse", "HEAD")+",dir/module")
			r.git("commit", "-q", "-m", "x")
			r.check("modes", r.head())
			r.git("branch", "side", "HEAD~2")
			r.git("checkout", "-q", "-f", "side")
			r.write("side", "1")
			r.commit()
			r.git("merge", "-q", "-m", "m", "-X", "theirs", "master@{0}")
			if n := strings.Count(string(r.head()), "\nparent "); n != 2 {
				t.Fatalf("%d parents", n)
			}
			r.check("a merge", r.head())
			r.git("rm", "-rq", "--cached", ".")
			r.git("commit", "-q", "-m", "x")
			r.check("an empty tree", r.head())
		})
	}
}

// git calls the wrapper with its own environment and folder.
func TestCommitObjectsFindTheRepo(t *testing.T) {
	r := newRepo(t, "sha1")
	r.write("a/b", "1")
	r.commit()
	r.write("a/b", "2")
	payload := r.commit()
	want := r.wanted()

	t.Chdir(t.TempDir())
	if commitObjects(payload) != nil {
		t.Error("objects outside of a repo")
	}
	shared := filepath.Join(t.TempDir(), "shared")
	r.git("clone", "-q", "--shared", r.dir, shared) // all objects are in the alternate
	tree := filepath.Join(t.TempDir(), "worktree")
	r.git("worktree", "add", "-q", tree)
	for _, dir := range []string{shared, tree, filepath.Join(tree, "a")} {
		t.Chdir(dir)
		if got := r.ids(commitObjects(payload)); !slices.Equal(got, want) {
			t.Errorf("%s: %v", dir, got)
		}
	}
	t.Chdir("/")
	t.Setenv("GIT_DIR", filepath.Join(r.dir, ".git"))
	if got := r.ids(commitObjects(payload)); !slices.Equal(got, want) {
		t.Errorf("GIT_DIR: %v", got)
	}
}

func TestCommitObjectsIgnoreReplacements(t *testing.T) {
	r := newRepo(t, "sha1")
	r.write("a", "1")
	r.commit()
	old := r.git("rev-parse", "HEAD")
	r.write("a", "2")
	payload := r.commit()
	want := r.wanted()
	r.git("replace", old, r.git("commit-tree", "-m", "another", "HEAD^{tree}"))
	if got := r.ids(commitObjects(payload)); !slices.Equal(got, want) {
		t.Errorf("%v, want %v", got, want)
	}
}

func TestCommitObjectsLimits(t *testing.T) {
	r := newRepo(t, "sha1")
	r.write("kept", "1")
	r.commit()
	for i := range maxChanges {
		r.write(fmt.Sprintf("f%04d", i), "1")
	}
	payload := r.commit()
	if got := commitObjects(payload); len(got) < 1000 {
		t.Errorf("%d changes: %q", maxChanges, got)
	}
	r.git("reset", "-q", "--soft", "HEAD~")
	r.write("one more", "1")
	if got := commitObjects(r.commit()); string(got) != tooMany {
		t.Errorf("%d changes: %d bytes", maxChanges+1, len(got))
	}

	// One change in a folder that is too large.
	const long = 200
	for i := range maxObjects / long {
		r.write("big/"+fmt.Sprintf("%0*d", long, i), "1")
	}
	r.commit()
	r.write("big/x", "1")
	if got := commitObjects(r.commit()); string(got) != tooMany {
		t.Errorf("a large folder: %d bytes", len(got))
	}
}

// A partial clone can lack the trees. The wrapper must not fetch them.
func TestCommitObjectsNeverFetch(t *testing.T) {
	r := newRepo(t, "sha1")
	r.write("a/b", "1")
	r.commit()
	r.write("a/b", "2")
	payload := r.commit()
	r.git("config", "uploadpack.allowFilter", "true")
	r.git("config", "uploadpack.allowAnySHA1InWant", "true")
	clone := filepath.Join(t.TempDir(), "clone")
	r.git("clone", "-q", "--no-checkout", "--filter=tree:0", "file://"+r.dir, clone)
	t.Chdir(clone)
	missing := func() string {
		c := exec.Command("git", "rev-list", "--objects", "--missing=print", "HEAD")
		out, err := c.Output()
		if err != nil {
			t.Fatal(err)
		}
		return string(out)
	}
	before := missing()
	if !strings.Contains(before, "?") {
		t.Fatal("the clone has every object")
	}
	if got := commitObjects(payload); got != nil {
		t.Errorf("objects %q", got)
	}
	if missing() != before {
		t.Error("the wrapper fetched objects")
	}
}

// Whatever git does, the wrapper goes on, and soon.
func TestCommitObjectsWithABrokenGit(t *testing.T) {
	id := strings.Repeat("a", 40)
	payload := []byte("tree " + id + "\n")
	for name, body := range map[string]string{
		"hangs":           "exec sleep 60",
		"child hangs":     "sleep 5 & wait",
		"fails":           "exit 1",
		"no answer":       "read x",
		"other object":    "echo " + strings.Repeat("b", 40) + " tree 0; echo",
		"other type":      "echo " + id + " blob 0; echo",
		"negative size":   "echo " + id + " tree -5; echo",
		"short object":    "echo " + id + " tree 100; echo abc",
		"not a tree":      "echo " + id + " tree 3; echo abc",
		"missing":         "echo " + id + " missing",
		"endless garbage": "exec yes",
	} {
		git := filepath.Join(t.TempDir(), "git")
		if err := os.WriteFile(git, []byte("#!/bin/sh\n"+body+"\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		start := time.Now()
		if got := objectsFrom(git, payload, 300*time.Millisecond); got != nil {
			t.Errorf("%s: %q", name, got)
		}
		if d := time.Since(start); d > 3*time.Second {
			t.Errorf("%s: took %v", name, d)
		}
	}
	if objectsFrom("/nonexistent", payload, time.Second) != nil {
		t.Error("objects without git")
	}
	for _, p := range []string{"", "tree abc\n", "tree " + id, "object " + id + "\ntype commit\n", "x\ntree " + id + "\n"} {
		if objectsFrom("/nonexistent", []byte(p), time.Second) != nil {
			t.Errorf("objects for %q", p)
		}
	}
}

// The objects go after the remote. A relay that refuses the message gets the payload alone.
func TestSignSendsObjects(t *testing.T) {
	r := newRepo(t, "sha1")
	r.write("a", "1")
	payload := r.commit()
	objects := string(commitObjects(payload))
	if !strings.HasPrefix(objects, "tree ") {
		t.Fatalf("objects %q", objects)
	}
	alone := payloadMsg(string(payload), "")
	noRemote := sshwire.AppendString([]byte(alone), nil)
	full := string(sshwire.AppendString(noRemote, []byte(objects)))
	for _, old := range []bool{false, true} {
		ch := make(chan string, 8)
		sock := funcAgent(t, func(msg []byte) []byte {
			ch <- string(msg)
			if old && string(msg) != alone {
				return []byte{5}
			}
			return []byte{6}
		})
		keygen, _ := fakeKeygen(t)
		env := append([]string{"AGENT_SIGN_PREFER=", "TEST_DIR=" + r.dir}, noGitConfig...)
		if err := runEnv(t, sock, keygen, env, "-Y", "sign", "-n", "git", "-f", "k", payloadFile(t, string(payload))); err != nil {
			t.Fatal(err)
		}
		want := []string{full}
		if old {
			want = append(want, alone)
		}
		var got []string
		for len(ch) > 0 {
			got = append(got, <-ch)
		}
		if !slices.Equal(got, want) {
			t.Errorf("old=%v: the agent got %q", old, got)
		}
	}
}

func FuzzParseTree(f *testing.F) {
	f.Add([]byte("100644 a\x00aaaaaaaaaaaaaaaaaaaa40000 b\x00bbbbbbbbbbbbbbbbbbbb"), false)
	f.Add([]byte("40000 b\x00bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"), true)
	f.Fuzz(func(t *testing.T, b []byte, long bool) {
		n := 20
		if long {
			n = 32
		}
		tree, err := parseTree(b, n)
		if err != nil {
			return
		}
		size := 0
		for _, name := range tree.names {
			e := tree.entries[name]
			if strings.TrimSuffix(name, "/") == "" && name != "/" || len(e.id) != 2*n {
				t.Fatalf("%q: %+v", name, e)
			}
			size += len(strings.TrimSuffix(name, "/")) + n + 2
		}
		if size > len(b) || len(tree.names) != len(tree.entries) {
			t.Fatalf("%d bytes from %d", size, len(b))
		}
	})
}
