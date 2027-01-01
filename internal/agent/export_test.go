package agent

import (
	"context"
	"time"

	"github.com/gustaferiksson/fleet/internal/approvals"
)

func (s *Server) RecordSample(ctx context.Context) error { return s.recordSample(ctx) }

func (s *Server) SaveSamples() { s.saveSamples() }

func (s *Server) RecordDialog(closed approvals.Closed) { s.recordDialog(closed) }

func (s *Server) RecordVersion() { s.recordVersion() }

func SetEventIntervals(heartbeat, snapshot time.Duration) (restore func()) {
	previousHeartbeat, previousSnapshot := heartbeatInterval, snapshotInterval
	heartbeatInterval, snapshotInterval = heartbeat, snapshot
	return func() { heartbeatInterval, snapshotInterval = previousHeartbeat, previousSnapshot }
}
