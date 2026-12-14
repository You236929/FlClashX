package core

import (
	"context"
	"sync"
	"time"

	"github.com/metacubex/mihomo/tunnel/statistic"
)

// mihomo announces a connection only as it opens, and has no hook for its
// close; the request list learns the traffic and close from these reports.
const requestTrafficInterval = time.Second

// A full bulk queue drops a report; a closed request holds its connection only this many retries.
const requestTrafficCloseRetries = 5

type RequestTraffic struct {
	Id       string `json:"id"`
	Upload   int64  `json:"upload"`
	Download int64  `json:"download"`
	Closed   bool   `json:"closed,omitempty"`
}

type watchedRequest struct {
	tracker  statistic.Tracker
	upload   int64
	download int64
	// The tracker is announced before the manager stores it, so a request
	// missing from the manager on its first report may still be opening.
	fresh         bool
	closedReports int
}

type requestTrafficWatch struct {
	mu       sync.Mutex
	requests map[string]*watchedRequest
	running  bool
	// The host watches only while its UI can show the list. A paused watch
	// keeps no tracker and no ticker, and resumes from the manager's live
	// connections, so a hidden window or a backgrounded app costs nothing.
	paused     bool
	watchSeq   uint64
	generation uint64
	stop       context.CancelFunc
}

var currentRequestTraffic = requestTrafficWatch{
	requests: map[string]*watchedRequest{},
}

func (w *requestTrafficWatch) add(tracker statistic.Tracker) (start bool) {
	info := tracker.Info()
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.paused {
		// Nobody is listening: holding the tracker would only grow the map.
		return false
	}
	w.requests[tracker.ID()] = &watchedRequest{
		tracker:  tracker,
		upload:   info.UploadTotal.Load(),
		download: info.DownloadTotal.Load(),
		fresh:    true,
	}
	start = !w.running
	w.running = true
	return start
}

func (w *requestTrafficWatch) collect(
	isOpen func(id string) bool,
	queue func([]RequestTraffic) (queued bool),
) (watching bool) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.paused {
		w.running = false
		return false
	}
	var changed []RequestTraffic
	for id, request := range w.requests {
		if request.closedReports > 0 || !request.fresh && !isOpen(id) {
			request.closedReports++
		}
		request.fresh = false
		info := request.tracker.Info()
		upload, download := info.UploadTotal.Load(), info.DownloadTotal.Load()
		closed := request.closedReports > 0
		if closed || upload != request.upload || download != request.download {
			changed = append(changed, RequestTraffic{Id: id, Upload: upload, Download: download, Closed: closed})
		}
	}
	queued := len(changed) == 0 || queue(changed)
	if queued {
		for _, traffic := range changed {
			request := w.requests[traffic.Id]
			request.upload, request.download = traffic.Upload, traffic.Download
		}
	}
	for id, request := range w.requests {
		if request.closedReports > 0 && (queued || request.closedReports > requestTrafficCloseRetries) {
			delete(w.requests, id)
		}
	}
	w.running = len(w.requests) > 0
	return w.running
}

func (w *requestTrafficWatch) clear() {
	w.mu.Lock()
	defer w.mu.Unlock()
	clear(w.requests)
	w.running = false
}

// seed adopts the connections the manager already knows, so a resumed watch
// reports their totals again without waiting for a new connection. It reads
// the manager outside the lock: the notify hook takes this lock while the
// manager holds its own.
func (w *requestTrafficWatch) seed() {
	type seedRequest struct {
		id               string
		tracker          statistic.Tracker
		upload, download int64
	}
	var seeds []seedRequest
	statistic.DefaultManager.Range(func(tracker statistic.Tracker) bool {
		info := tracker.Info()
		seeds = append(seeds, seedRequest{
			id:       tracker.ID(),
			tracker:  tracker,
			upload:   info.UploadTotal.Load(),
			download: info.DownloadTotal.Load(),
		})
		return true
	})
	if len(seeds) == 0 {
		return
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.paused {
		return
	}
	for _, seed := range seeds {
		if _, exists := w.requests[seed.id]; exists {
			continue
		}
		w.requests[seed.id] = &watchedRequest{
			tracker:  seed.tracker,
			upload:   seed.upload,
			download: seed.download,
		}
	}
}

// startLocked runs the ticker under its own generation, so a goroutine that
// is winding down never releases a watch that has already restarted.
func (w *requestTrafficWatch) startLocked() {
	ctx, cancel := context.WithCancel(context.Background())
	w.generation++
	generation := w.generation
	w.stop = cancel
	w.running = true
	go runRequestTrafficWatch(ctx, generation)
}

func (w *requestTrafficWatch) finish(generation uint64) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if generation != w.generation {
		return
	}
	w.running = false
	w.stop = nil
}

func (w *requestTrafficWatch) pauseLocked() {
	if w.stop != nil {
		w.stop()
		w.stop = nil
	}
	// Invalidates the ticker's own finish, which may still be unwinding.
	w.generation++
	w.paused = true
	w.running = false
	clear(w.requests)
}

func watchRequestTraffic(tracker statistic.Tracker) {
	if !currentRequestTraffic.add(tracker) {
		return
	}
	currentRequestTraffic.mu.Lock()
	defer currentRequestTraffic.mu.Unlock()
	if currentRequestTraffic.paused {
		return
	}
	currentRequestTraffic.startLocked()
}

// handleWatchRequestTraffic is the host's visibility switch: the reports only
// feed the connection list, so they stop while that list cannot be seen.
func handleWatchRequestTraffic(watch bool, seq uint64) bool {
	currentRequestTraffic.mu.Lock()
	if seq < currentRequestTraffic.watchSeq {
		watching := !currentRequestTraffic.paused
		currentRequestTraffic.mu.Unlock()
		return watching
	}
	currentRequestTraffic.watchSeq = seq
	if !watch {
		currentRequestTraffic.pauseLocked()
		currentRequestTraffic.mu.Unlock()
		return false
	}
	resumed := currentRequestTraffic.stop == nil
	currentRequestTraffic.paused = false
	currentRequestTraffic.mu.Unlock()
	if resumed {
		currentRequestTraffic.seed()
	}
	currentRequestTraffic.mu.Lock()
	defer currentRequestTraffic.mu.Unlock()
	if currentRequestTraffic.paused {
		return false
	}
	if currentRequestTraffic.stop != nil {
		return true
	}
	if len(currentRequestTraffic.requests) == 0 {
		return false
	}
	currentRequestTraffic.startLocked()
	return true
}

// A detached engine never releases the watch it held, so the core releases it.
func stopRequestTrafficWatch() {
	currentRequestTraffic.mu.Lock()
	defer currentRequestTraffic.mu.Unlock()
	currentRequestTraffic.watchSeq = max(currentRequestTraffic.watchSeq, methodCallSeq.Add(1))
	currentRequestTraffic.pauseLocked()
}

func runRequestTrafficWatch(ctx context.Context, generation uint64) {
	ticker := time.NewTicker(requestTrafficInterval)
	defer ticker.Stop()
	defer currentRequestTraffic.finish(generation)
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if !hasEventListener() {
				currentRequestTraffic.clear()
				return
			}
			watching := currentRequestTraffic.collect(
				func(id string) bool {
					return statistic.DefaultManager.Get(id) != nil
				},
				func(changed []RequestTraffic) bool {
					return sendMessage(RequestTrafficMessage, changed)
				},
			)
			if !watching {
				return
			}
		}
	}
}
