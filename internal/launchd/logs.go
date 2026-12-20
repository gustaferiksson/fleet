//go:build darwin

package launchd

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"iter"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/gustaferiksson/fleet/internal/agent"
)

const unifiedLogTime = "2006-01-02 15:04:05.999999-0700"

var unifiedLogPriorities = map[string]int{"Fault": 2, "Error": 3, "Default": 5, "Info": 6, "Debug": 7}

type logFile struct {
	path     string
	priority int
	modTime  time.Time
}

func (h *Host) Logs(ctx context.Context, service string, lines int, follow bool) iter.Seq2[agent.LogLine, error] {
	return func(yield func(agent.LogLine, error) bool) {
		j, err := printJob(ctx, service)
		if err != nil {
			yield(agent.LogLine{}, err)
			return
		}
		if !j.loaded {
			yield(agent.LogLine{}, errors.New(service+" is not loaded"))
			return
		}

		history, live := unifiedLog(ctx, j.program)
		if files := j.logFiles(); len(files) > 0 {
			history, live = fileLog(ctx, files, lines)
		}

		recent, err := last(history, lines)
		if err != nil {
			yield(agent.LogLine{}, err)
			return
		}
		for _, line := range recent {
			if !yield(line, nil) {
				return
			}
		}

		if !follow {
			return
		}
		for line, err := range live {
			if !yield(line, err) || err != nil {
				return
			}
		}
	}
}

func (j job) logFiles() []logFile {
	files := []logFile{}
	if j.stdout != "" {
		files = append(files, logFile{path: j.stdout, priority: 6})
	}
	if j.stderr != "" && j.stderr != j.stdout {
		files = append(files, logFile{path: j.stderr, priority: 3})
	}
	return files
}

func last(lines iter.Seq2[agent.LogLine, error], n int) ([]agent.LogLine, error) {
	recent := []agent.LogLine{}
	for line, err := range lines {
		if err != nil {
			return nil, err
		}

		recent = append(recent, line)
		if len(recent) > 2*n {
			recent = slices.Clone(recent[len(recent)-n:])
		}
	}
	return recent[max(len(recent)-n, 0):], nil
}

func fileLog(ctx context.Context, files []logFile, lines int) (history, live iter.Seq2[agent.LogLine, error]) {
	existing := []logFile{}
	for _, f := range files {
		info, err := os.Stat(f.path)
		if err == nil {
			existing = append(existing, logFile{path: f.path, priority: f.priority, modTime: info.ModTime().UTC()})
		}
	}
	slices.SortFunc(existing, func(a, b logFile) int { return a.modTime.Compare(b.modTime) })

	live = tailLines(ctx, files, func(logFile) time.Time { return time.Now().UTC() }, "-n", "0", "-F")
	if len(existing) == 0 {
		return func(func(agent.LogLine, error) bool) {}, live
	}
	return tailLines(ctx, existing, func(f logFile) time.Time { return f.modTime }, "-n", strconv.Itoa(lines)), live
}

func tailLines(ctx context.Context, files []logFile, stamp func(logFile) time.Time, flags ...string) iter.Seq2[agent.LogLine, error] {
	args := flags
	for _, f := range files {
		args = append(args, f.path)
	}

	return func(yield func(agent.LogLine, error) bool) {
		current := files[0]
		for text, err := range commandLines(ctx, "/usr/bin/tail", args...) {
			if err != nil {
				yield(agent.LogLine{}, err)
				return
			}
			if text == "" {
				continue
			}

			if f, ok := tailHeader(text, files); ok {
				current = f
				continue
			}

			if !yield(agent.LogLine{Time: stamp(current), Priority: current.priority, Message: text}, nil) {
				return
			}
		}
	}
}

func tailHeader(text string, files []logFile) (logFile, bool) {
	path, ok := strings.CutPrefix(text, "==> ")
	if !ok {
		return logFile{}, false
	}

	path, ok = strings.CutSuffix(path, " <==")
	index := slices.IndexFunc(files, func(f logFile) bool { return f.path == path })
	if !ok || index < 0 {
		return logFile{}, false
	}
	return files[index], true
}

func unifiedLog(ctx context.Context, program string) (history, live iter.Seq2[agent.LogLine, error]) {
	if program == "" {
		failed := func(yield func(agent.LogLine, error) bool) {
			yield(agent.LogLine{}, errors.New("job has no program to read logs for"))
		}
		return failed, failed
	}

	name := strings.NewReplacer(`\`, `\\`, `"`, `\"`).Replace(filepath.Base(program))
	predicate := `process == "` + name + `"`
	history = unifiedLogLines(ctx, "show", "--last", "1h", "--style", "ndjson", "--predicate", predicate)
	live = unifiedLogLines(ctx, "stream", "--style", "ndjson", "--predicate", predicate)
	return history, live
}

func unifiedLogLines(ctx context.Context, args ...string) iter.Seq2[agent.LogLine, error] {
	return func(yield func(agent.LogLine, error) bool) {
		for text, err := range commandLines(ctx, "/usr/bin/log", args...) {
			if err != nil {
				yield(agent.LogLine{}, err)
				return
			}
			if !strings.HasPrefix(text, "{") {
				continue
			}

			line, isEvent, err := parseUnifiedLog([]byte(text))
			if err == nil && !isEvent {
				continue
			}
			if !yield(line, err) || err != nil {
				return
			}
		}
	}
}

func parseUnifiedLog(data []byte) (agent.LogLine, bool, error) {
	var entry struct {
		EventType   string `json:"eventType"`
		Timestamp   string `json:"timestamp"`
		MessageType string `json:"messageType"`
		Message     string `json:"eventMessage"`
	}
	if err := json.Unmarshal(data, &entry); err != nil {
		return agent.LogLine{}, false, fmt.Errorf("log entry: %w", err)
	}
	if entry.EventType != "logEvent" {
		return agent.LogLine{}, false, nil
	}

	stamp, err := time.Parse(unifiedLogTime, entry.Timestamp)
	if err != nil {
		return agent.LogLine{}, false, fmt.Errorf("log timestamp %q: %w", entry.Timestamp, err)
	}

	priority, ok := unifiedLogPriorities[entry.MessageType]
	if !ok {
		priority = 6
	}
	return agent.LogLine{Time: stamp.UTC(), Priority: priority, Message: entry.Message}, true, nil
}

func commandLines(ctx context.Context, name string, args ...string) iter.Seq2[string, error] {
	return func(yield func(string, error) bool) {
		var stderr bytes.Buffer
		cmd := exec.CommandContext(ctx, name, args...)
		cmd.Stderr = &stderr
		stdout, err := cmd.StdoutPipe()
		if err != nil {
			yield("", err)
			return
		}
		if err := cmd.Start(); err != nil {
			yield("", err)
			return
		}

		scanner := bufio.NewScanner(stdout)
		scanner.Buffer(make([]byte, 64*1024), 1<<20)
		for scanner.Scan() {
			if !yield(scanner.Text(), nil) {
				cmd.Process.Kill()
				cmd.Wait()
				return
			}
		}

		if err := scanner.Err(); err != nil {
			cmd.Process.Kill()
			cmd.Wait()
			yield("", err)
			return
		}
		if err := cmd.Wait(); err != nil && ctx.Err() == nil {
			yield("", fmt.Errorf("%s: %w: %s", filepath.Base(name), err, bytes.TrimSpace(stderr.Bytes())))
		}
	}
}
