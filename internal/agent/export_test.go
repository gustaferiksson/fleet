package agent

import (
	"context"
	"time"
)

func (s *Server) RecordSample(ctx context.Context) error { return s.recordSample(ctx) }

func (s *Server) SaveSamples() { s.saveSamples() }

func SetEventIntervals(heartbeat, snapshot time.Duration) (restore func()) {
	previousHeartbeat, previousSnapshot := heartbeatInterval, snapshotInterval
	heartbeatInterval, snapshotInterval = heartbeat, snapshot
	return func() { heartbeatInterval, snapshotInterval = previousHeartbeat, previousSnapshot }
}
