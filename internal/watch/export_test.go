package watch

import (
	"slices"
	"time"
)

func SetStreamTiming(silence, reconnect time.Duration) (restore func()) {
	previousSilence, previousDelays := heartbeatTimeout, slices.Clone(reconnectDelays)
	heartbeatTimeout = silence
	reconnectDelays = []time.Duration{reconnect}
	return func() { heartbeatTimeout, reconnectDelays = previousSilence, previousDelays }
}
