package agent

import (
	"context"
	"encoding/json"
	"log"
	"math"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"time"

	"github.com/gustaferiksson/fleet/internal/atomicfile"
	"github.com/gustaferiksson/fleet/internal/keys"
)

const (
	sampleInterval  = time.Minute
	averageInterval = 5 * time.Minute
	saveInterval    = 10 * time.Minute
	samplesKept     = 24 * time.Hour
	averagesKept    = 7 * 24 * time.Hour

	samplesFile = "metrics.json"
)

type Sample struct {
	Time        time.Time `json:"time"`
	CPU         float64   `json:"cpu"`
	Temperature *float64  `json:"temperature,omitempty"`
	Memory      float64   `json:"memory"`
	Disk        float64   `json:"disk"`
	Traffic     *Traffic  `json:"traffic,omitempty"`
}

type sampleHistory struct {
	Day  []Sample `json:"day"`
	Week []Sample `json:"week"`
}

func (h *sampleHistory) add(sample Sample) {
	h.Day = keepRecent(h.Day, sample.Time, samplesKept)
	h.Week = keepRecent(h.Week, sample.Time, averagesKept)

	if n := len(h.Day); n > 0 {
		slot := h.Day[n-1].Time.Truncate(averageInterval)
		if sample.Time.Sub(slot) >= averageInterval {
			h.Week = append(h.Week, average(h.Day, slot))
		}
	}
	h.Day = append(h.Day, sample)
}

// Samples from the future go too: a host without a clock battery can boot with a wrong time.
func keepRecent(samples []Sample, now time.Time, kept time.Duration) []Sample {
	return slices.DeleteFunc(samples, func(s Sample) bool { return !s.Time.Before(now) || now.Sub(s.Time) > kept })
}

func average(samples []Sample, since time.Time) Sample {
	sum, count := Sample{Time: since}, 0.0
	heat, heatCount := 0.0, 0.0
	traffic, trafficCount := Traffic{}, 0.0
	for _, s := range samples {
		if s.Time.Before(since) {
			continue
		}
		sum.CPU += s.CPU
		sum.Memory += s.Memory
		sum.Disk += s.Disk
		count++
		if s.Temperature != nil {
			heat += *s.Temperature
			heatCount++
		}
		if s.Traffic != nil {
			traffic.Down += s.Traffic.Down
			traffic.Up += s.Traffic.Up
			trafficCount++
		}
	}

	mean := Sample{Time: since, CPU: oneDecimal(sum.CPU / count), Memory: oneDecimal(sum.Memory / count), Disk: oneDecimal(sum.Disk / count)}
	if heatCount > 0 {
		mean.Temperature = new(oneDecimal(heat / heatCount))
	}
	if trafficCount > 0 {
		mean.Traffic = &Traffic{Down: math.Round(traffic.Down / trafficCount), Up: math.Round(traffic.Up / trafficCount)}
	}
	return mean
}

func oneDecimal(value float64) float64 {
	return math.Round(value*10) / 10
}

func (u Usage) percent() float64 {
	if u.TotalBytes == 0 {
		return 0
	}
	return oneDecimal(100 * float64(u.UsedBytes) / float64(u.TotalBytes))
}

func (s *Server) recordSamples(ctx context.Context) {
	ticker := time.NewTicker(sampleInterval)
	defer ticker.Stop()

	savedAt := s.opts.Now()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}

		if err := s.recordSample(ctx); err != nil {
			log.Printf("metrics: %v", err)
			continue
		}
		if s.opts.Now().Sub(savedAt) >= saveInterval {
			s.saveSamples()
			savedAt = s.opts.Now()
		}
	}
}

func (s *Server) recordSample(ctx context.Context) error {
	metrics, err := s.opts.Host.Metrics(ctx)
	if err != nil {
		return err
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	s.samples.add(Sample{
		Time:        s.opts.Now().UTC().Truncate(time.Second),
		CPU:         oneDecimal(metrics.CPU.Percent),
		Temperature: metrics.CPU.Temperature,
		Memory:      metrics.Memory.percent(),
		Disk:        metrics.Disk.percent(),
		Traffic:     metrics.Traffic,
	})
	return nil
}

func (s *Server) saveSamples() {
	s.mu.Lock()
	defer s.mu.Unlock()

	data, err := json.Marshal(s.samples)
	if err != nil {
		log.Printf("saving metrics: %v", err)
		return
	}

	if err := atomicfile.Write(filepath.Join(s.opts.StateDir, samplesFile), data); err != nil {
		log.Printf("saving metrics: %v", err)
	}
}

func loadSamples(path string) sampleHistory {
	data, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		return sampleHistory{}
	}

	var samples sampleHistory
	if err == nil {
		err = json.Unmarshal(data, &samples)
	}
	if err != nil {
		log.Printf("starting without earlier metrics: %v", err)
		return sampleHistory{}
	}
	return samples
}

func (s *Server) handleMetrics(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authorize(w, r, keys.Read); !ok {
		return
	}

	span := r.URL.Query().Get("range")
	if span != "day" && span != "week" {
		http.Error(w, "range must be day or week", http.StatusBadRequest)
		return
	}

	s.mu.Lock()
	samples := append([]Sample{}, s.samples.Day...)
	if span == "week" {
		samples = append([]Sample{}, s.samples.Week...)
	}
	s.mu.Unlock()

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(samples)
}
