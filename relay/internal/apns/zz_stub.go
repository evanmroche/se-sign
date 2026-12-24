package apns

import "errors"

// ErrUnregistered is a stub. Team cli owns the real one.
var ErrUnregistered = errors.New("apns: the device token is not registered")
