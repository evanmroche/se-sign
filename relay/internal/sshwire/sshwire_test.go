package sshwire

import (
	"bytes"
	"testing"
)

func TestReader(t *testing.T) {
	b := AppendUint32(AppendString([]byte{1, 7}, []byte("abc")), 9)
	r := NewReader(append(b, 'x', 'y'))
	if !r.Bool() || r.Byte() != 7 || string(r.String()) != "abc" || r.Uint32() != 9 {
		t.Fatal("wrong values")
	}
	if r.Done() == nil {
		t.Fatal("trailing bytes accepted")
	}
	if string(r.Raw(2)) != "xy" || r.Done() != nil || r.Err() != nil {
		t.Fatal("wrong end")
	}
}

func TestReaderErrors(t *testing.T) {
	for name, c := range map[string]struct {
		in   []byte
		read func(*Reader)
	}{
		"byte":         {nil, func(r *Reader) { r.Byte() }},
		"bool 2":       {[]byte{2}, func(r *Reader) { r.Bool() }},
		"uint32":       {[]byte{0, 0, 0}, func(r *Reader) { r.Uint32() }},
		"short string": {[]byte{0, 0, 0, 2, 'a'}, func(r *Reader) { r.String() }},
		"huge string":  {[]byte{0xff, 0xff, 0xff, 0xff, 'a'}, func(r *Reader) { r.String() }},
		"raw":          {[]byte{1}, func(r *Reader) { r.Raw(2) }},
		"negative raw": {[]byte{1}, func(r *Reader) { r.Raw(-1) }},
	} {
		r := NewReader(c.in)
		c.read(r)
		if r.Err() == nil || r.Done() == nil {
			t.Errorf("%s: no error", name)
		}
		// Every read after an error gives a zero value.
		if r.Byte() != 0 || r.Bool() || r.Uint32() != 0 || r.String() != nil || r.Raw(0) != nil {
			t.Errorf("%s: a value after the error", name)
		}
	}
}

// ops drives the reader: each byte picks the next read. What was read without error must
// write back to the same bytes.
func FuzzReader(f *testing.F) {
	f.Add([]byte{3, 3, 2, 1}, append(AppendString(AppendString(nil, []byte("ssh")), nil), 0, 0, 0, 1, 1))
	f.Add([]byte{0, 4}, []byte{5, 1, 2, 3})
	f.Fuzz(func(t *testing.T, ops, in []byte) {
		r := NewReader(in)
		var out []byte
		for _, op := range ops {
			var next []byte
			switch op % 5 {
			case 0:
				next = append(next, r.Byte())
			case 1:
				if r.Bool() {
					next = append(next, 1)
				} else {
					next = append(next, 0)
				}
			case 2:
				next = AppendUint32(next, r.Uint32())
			case 3:
				next = AppendString(next, r.String())
			case 4:
				next = append(next, r.Raw(int(op)-8)...)
			}
			if r.Err() != nil {
				if r.Done() == nil {
					t.Fatal("Done forgot the error")
				}
				return
			}
			out = append(out, next...)
		}
		if !bytes.HasPrefix(in, out) || (r.Done() == nil) != (len(in) == len(out)) {
			t.Fatalf("%x -> %x", in, out)
		}
	})
}
