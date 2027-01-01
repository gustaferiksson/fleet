package agent

import (
	"context"
	"math"
	"sync"
	"time"
)

const (
	trafficPause   = 200 * time.Millisecond
	trafficMinimum = time.Second
	trafficMaximum = 2 * time.Minute
)

type Traffic struct {
	Down float64 `json:"down"`
	Up   float64 `json:"up"`
}

type TrafficMeter struct {
	mu     sync.Mutex
	last   Traffic
	lastAt time.Time
	speed  *Traffic
}

// Speed turns the bytes that the network cards have counted into bytes a second since the previous call.
func (m *TrafficMeter) Speed(ctx context.Context, count func(context.Context) (Traffic, bool)) *Traffic {
	m.mu.Lock()
	defer m.mu.Unlock()

	if age := time.Since(m.lastAt); m.speed != nil && age < trafficMinimum {
		return m.speed
	} else if age > trafficMaximum {
		first, ok := count(ctx)
		if !ok {
			return nil
		}
		m.last, m.lastAt = first, time.Now()

		select {
		case <-ctx.Done():
			m.lastAt, m.speed = time.Time{}, nil
			return nil
		case <-time.After(trafficPause):
		}
	}

	current, ok := count(ctx)
	if !ok {
		return nil
	}
	seconds := time.Since(m.lastAt).Seconds()
	// A card that was unplugged takes its count along.
	m.speed = &Traffic{
		Down: math.Round(max(current.Down-m.last.Down, 0) / seconds),
		Up:   math.Round(max(current.Up-m.last.Up, 0) / seconds),
	}
	m.last, m.lastAt = current, time.Now()
	return m.speed
}
