// Package sshwire reads and writes the SSH wire types of RFC 4251.
package sshwire

import (
	"encoding/binary"
	"errors"
)

// ErrShort is returned when a message ends early or has trailing bytes.
var ErrShort = errors.New("sshwire: malformed message")

// Reader reads SSH wire types from a byte slice. After the first error every
// read returns a zero value, and Err reports the error.
type Reader struct {
	b   []byte
	err error
}

// NewReader returns a Reader over b.
func NewReader(b []byte) *Reader { return &Reader{b: b} }

// Byte reads one byte.
func (r *Reader) Byte() byte {
	if r.err != nil || len(r.b) < 1 {
		r.err = ErrShort
		return 0
	}
	v := r.b[0]
	r.b = r.b[1:]
	return v
}

// Bool reads a boolean. Any value other than 0 or 1 is an error.
func (r *Reader) Bool() bool {
	v := r.Byte()
	if v > 1 {
		r.err = ErrShort
		return false
	}
	return v == 1
}

// Uint32 reads a big-endian uint32.
func (r *Reader) Uint32() uint32 {
	if r.err != nil || len(r.b) < 4 {
		r.err = ErrShort
		return 0
	}
	v := binary.BigEndian.Uint32(r.b)
	r.b = r.b[4:]
	return v
}

// String reads a length-prefixed string. The result aliases the input.
func (r *Reader) String() []byte {
	n := r.Uint32()
	if r.err != nil || uint64(n) > uint64(len(r.b)) {
		r.err = ErrShort
		return nil
	}
	v := r.b[:n]
	r.b = r.b[n:]
	return v
}

// Raw reads exactly n bytes.
func (r *Reader) Raw(n int) []byte {
	if r.err != nil || n < 0 || n > len(r.b) {
		r.err = ErrShort
		return nil
	}
	v := r.b[:n]
	r.b = r.b[n:]
	return v
}

// Err returns the first error, if any.
func (r *Reader) Err() error { return r.err }

// Done reports an error unless every byte was read without error.
func (r *Reader) Done() error {
	if r.err != nil {
		return r.err
	}
	if len(r.b) != 0 {
		return ErrShort
	}
	return nil
}

// AppendString appends a length-prefixed string.
func AppendString(b, s []byte) []byte {
	b = binary.BigEndian.AppendUint32(b, uint32(len(s)))
	return append(b, s...)
}

// AppendUint32 appends a big-endian uint32.
func AppendUint32(b []byte, v uint32) []byte {
	return binary.BigEndian.AppendUint32(b, v)
}
