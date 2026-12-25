package server

import (
	"context"

	"github.com/evanmroche/agent-sign/relay/internal/apns"
)

type fakePusher struct{ ch chan string }

func (*fakePusher) HasKey(string) bool { return true }

func (f *fakePusher) Send(ctx context.Context, env, token string, n apns.Notification) error {
	f.ch <- env + " " + token + " " + n.ID + " " + n.RK
	return nil
}

func (f *fakePusher) Clear(ctx context.Context, env, token string, n apns.Notification) error {
	f.ch <- "clear " + env + " " + token + " " + n.ID + " " + n.RK
	return nil
}
