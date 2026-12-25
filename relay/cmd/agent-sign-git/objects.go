package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"regexp"
	"strconv"
	"time"
)

// The limits of design.md, "The files that a commit changes". The device has the same.
const (
	maxObjects = 512 << 10
	maxChanges = 2000
)

// tooMany goes to the device in place of the objects of a commit that is over a limit.
const tooMany = "too many"

var errTooMany = errors.New("too many changes")

// objectsWait is how long all the work with git may take.
const objectsWait = 2 * time.Second

// commitHead is the start of a commit object: its tree, and its first parent if there is one.
var commitHead = regexp.MustCompile(`\Atree ([0-9a-f]{40}|[0-9a-f]{64})\n(?:parent ([0-9a-f]{40}|[0-9a-f]{64})\n)?`)

// commitObjects returns the git objects from which the device can find the files that the commit
// in payload changes, or tooMany. It returns nil for a tag, and after any error: the device then
// says that it has no list, and the signature does not depend on it.
func commitObjects(payload []byte) []byte {
	git, err := gitPath()
	if err != nil {
		return nil
	}
	return objectsFrom(git, payload, objectsWait)
}

func objectsFrom(git string, payload []byte, wait time.Duration) []byte {
	head := commitHead.FindSubmatch(payload)
	if head == nil {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), wait)
	defer cancel()
	done := make(chan []byte, 1)
	go func() {
		out, err := readObjects(ctx, git, string(head[1]), string(head[2]))
		if errors.Is(err, errTooMany) {
			out = []byte(tooMany)
		} else if err != nil {
			out = nil
		}
		done <- out
	}()
	select {
	case out := <-done:
		return out
	case <-ctx.Done():
		return nil
	}
}

func readObjects(ctx context.Context, git, tree, parent string) ([]byte, error) {
	ctx, stop := context.WithCancel(ctx)
	defer stop() // ends git after an error here
	cmd := exec.CommandContext(ctx, git, "cat-file", "--batch")
	// git gave this process its environment, such as GIT_DIR, so cat-file finds the same objects.
	cmd.Env = append(os.Environ(),
		// Never fetch. A git before 2.45 does not know the first one, but then allows no transport.
		"GIT_NO_LAZY_FETCH=1", "GIT_ALLOW_PROTOCOL=none", "GIT_TERMINAL_PROMPT=0",
		// A replaced object does not have the hash of its ID.
		"GIT_NO_REPLACE_OBJECTS=1")
	in, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	w := walk{in: in, out: bufio.NewReader(out), trees: map[string]*treeObject{}}
	err = w.commit(tree, parent)
	in.Close()
	stop()
	cmd.Wait() // its result does not matter: every object was read in full, or err is set
	return w.objects, err
}

// walk reads the objects on the way from a commit to its changed files.
type walk struct {
	in      io.Writer
	out     *bufio.Reader
	objects []byte // what the device gets
	trees   map[string]*treeObject
	changes int
}

func (w *walk) commit(tree, parent string) error {
	old := ""
	if parent != "" {
		b, err := w.read("commit", parent)
		if err != nil {
			return err
		}
		head := commitHead.FindSubmatch(b)
		if head == nil {
			return errors.New("bad parent commit")
		}
		old = string(head[1])
	}
	return w.compare(old, tree)
}

// compare reads the two trees and every tree under them that differs. "" is no tree.
func (w *walk) compare(old, new string) error {
	if old == new {
		return nil
	}
	a, err := w.tree(old)
	if err != nil {
		return err
	}
	b, err := w.tree(new)
	if err != nil {
		return err
	}
	for _, name := range a.names {
		if _, ok := b.entries[name]; !ok {
			if err := w.change(name, a.entries[name].id, ""); err != nil {
				return err
			}
		}
	}
	for _, name := range b.names {
		if e, was := b.entries[name], a.entries[name]; e != was {
			if err := w.change(name, was.id, e.id); err != nil {
				return err
			}
		}
	}
	return nil
}

func (w *walk) change(name, old, new string) error {
	if w.changes++; w.changes > maxChanges {
		return errTooMany
	}
	if name[len(name)-1] != '/' {
		return nil
	}
	return w.compare(old, new)
}

func (w *walk) tree(id string) (*treeObject, error) {
	if id == "" {
		return &treeObject{}, nil
	}
	if t := w.trees[id]; t != nil {
		return t, nil
	}
	b, err := w.read("tree", id)
	if err != nil {
		return nil, err
	}
	t, err := parseTree(b, len(id)/2)
	if err != nil {
		return nil, err
	}
	w.trees[id] = t
	return t, nil
}

// read gets one object from git, and adds it to the objects for the device.
func (w *walk) read(kind, id string) ([]byte, error) {
	if _, err := io.WriteString(w.in, id+"\n"); err != nil {
		return nil, err
	}
	// "<id> <type> <size>\n", or "<id> missing\n"
	line, err := w.out.ReadString('\n')
	if err != nil {
		return nil, err
	}
	var gotID, gotKind string
	var size int
	if n, _ := fmt.Sscanf(line, "%s %s %d\n", &gotID, &gotKind, &size); n != 3 || gotID != id || gotKind != kind || size < 0 {
		return nil, fmt.Errorf("no %s %s", kind, id)
	}
	head := kind + " " + strconv.Itoa(size) + "\x00"
	if size > maxObjects || len(w.objects)+len(head)+size > maxObjects {
		return nil, errTooMany
	}
	b := make([]byte, size+1) // git adds a newline
	if _, err := io.ReadFull(w.out, b); err != nil {
		return nil, err
	}
	b = b[:size]
	w.objects = append(append(w.objects, head...), b...)
	return b, nil
}

type treeEntry struct{ mode, id string }

// treeObject is one folder. The name of a folder in it ends with a slash, so a file and a folder
// with one name are two entries, as they are for git.
type treeObject struct {
	names   []string
	entries map[string]treeEntry
}

// parseTree reads the content of a tree object: "<octal mode> <name>\x00<hash>" for each entry.
func parseTree(b []byte, hashLen int) (*treeObject, error) {
	bad := errors.New("bad tree object")
	t := &treeObject{entries: map[string]treeEntry{}}
	for len(b) > 0 {
		head, rest, ok := bytes.Cut(b, []byte{0})
		mode, name, ok2 := bytes.Cut(head, []byte{' '})
		if !ok || !ok2 || len(name) == 0 || len(rest) < hashLen {
			return nil, bad
		}
		e := treeEntry{string(bytes.TrimLeft(mode, "0")), hex.EncodeToString(rest[:hashLen])}
		n := string(name)
		if e.mode == "40000" {
			n += "/"
		}
		if _, twice := t.entries[n]; twice {
			return nil, bad
		}
		t.names = append(t.names, n)
		t.entries[n] = e
		b = rest[hashLen:]
	}
	return t, nil
}
