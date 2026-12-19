package gip

import (
    "errors"
)

const DefaultMaxPayload uint32 = 16 * 1024 * 1024

type config struct {
    maxPayload uint32
}

type Option func(*config) error

// WithMaxPayload configures the maximum accepted/sent payload size.
func WithMaxPayload(n uint32) Option {
    return func(c *config) error {
        if n == 0 {
            return errors.New("gip: max payload must be greater than zero")
        }
        c.maxPayload = n
        return nil
    }
}

func applyOptions(opts []Option) (config, error) {
    c := config{maxPayload: DefaultMaxPayload}
    for _, opt := range opts {
        if opt == nil {
            continue
        }
        if err := opt(&c); err != nil {
            return config{}, err
        }
    }
    return c, nil
}
