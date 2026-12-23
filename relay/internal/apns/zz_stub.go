package apns

import "errors"

// ErrUnregistered is a stub so that this branch compiles. Team cli has the real one in
// apns.go (decision D7). Delete this file at merge.
var ErrUnregistered = errors.New("apns: device token is not registered")
