package caller

import (
	"bytes"
	"encoding/binary"
	"strings"
)

// procArgsAlign is how the macOS kernel pads the exec path in kern.procargs2: with NULs, up to
// the pointer size of a 64-bit process.
const procArgsAlign = 8

// parseProcArgs reads the macOS kern.procargs2 layout: int32 argc, the exec path, its NUL and
// NUL padding, then argc NUL-terminated arguments, then the environment. The environment can
// hold secrets, so the parser must never count into it. Every NUL after the padding is
// therefore an empty argument. Padding of another shape gives no command line. The file has no
// build tag, so that the tests run on every platform.
func parseProcArgs(b []byte) (exe, cmdline string) {
	if len(b) < 4 {
		return "", ""
	}
	argc := int(binary.LittleEndian.Uint32(b[0:4]))
	b = b[4:]
	i := bytes.IndexByte(b, 0)
	if i < 0 {
		return string(b), ""
	}
	exe = string(b[:i])
	start := (i/procArgsAlign + 1) * procArgsAlign
	if start > len(b) || len(bytes.Trim(b[i:start], "\x00")) > 0 {
		return exe, ""
	}
	b = b[start:]
	var args []string
	size := 0
	for len(args) < argc && len(b) > 0 {
		j := bytes.IndexByte(b, 0)
		if j < 0 {
			j = len(b)
		}
		args = append(args, string(b[:j]))
		size += j + 1
		if j == len(b) || size > maxCmdline {
			break
		}
		b = b[j+1:]
	}
	cmdline = strings.Join(args, " ")
	if len(cmdline) > maxCmdline {
		cmdline = cmdline[:maxCmdline]
	}
	return exe, cmdline
}
