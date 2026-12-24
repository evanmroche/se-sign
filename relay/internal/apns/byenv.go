package apns

import (
	"context"
	"fmt"
)

// ByEnv sends each push with the key of its environment. Both can be one Client. Nil: that key is
// not there.
type ByEnv struct{ Production, Development *Client }

func (e ByEnv) client(env string) (*Client, error) {
	c := e.Development
	if env == "production" {
		c = e.Production
	}
	if c == nil {
		return nil, fmt.Errorf("apns: the relay could not load its key for %s", env)
	}
	return c, nil
}

// HasKey is false when the key for env did not load.
func (e ByEnv) HasKey(env string) bool {
	_, err := e.client(env)
	return err == nil
}

// Send is Client.Send.
func (e ByEnv) Send(ctx context.Context, env, deviceToken string, n Notification) error {
	c, err := e.client(env)
	if err != nil {
		return err
	}
	return c.Send(ctx, env, deviceToken, n)
}

// Clear is Client.Clear.
func (e ByEnv) Clear(ctx context.Context, env, deviceToken string, n Notification) error {
	c, err := e.client(env)
	if err != nil {
		return err
	}
	return c.Clear(ctx, env, deviceToken, n)
}
