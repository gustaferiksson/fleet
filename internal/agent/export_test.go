package agent

import "time"

func SetEventIntervals(heartbeat, snapshot time.Duration) (restore func()) {
	previousHeartbeat, previousSnapshot := heartbeatInterval, snapshotInterval
	heartbeatInterval, snapshotInterval = heartbeat, snapshot
	return func() { heartbeatInterval, snapshotInterval = previousHeartbeat, previousSnapshot }
}
