package server

import (
	"bytes"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/testutil"
)

func newTestServer(t *testing.T) (*Server, *prometheus.Registry, *bytes.Buffer) {
	t.Helper()
	var logs bytes.Buffer
	reg := prometheus.NewRegistry()
	log := slog.New(slog.NewJSONHandler(&logs, &slog.HandlerOptions{Level: slog.LevelDebug}))
	s := New(log, BuildInfo{Version: "1.2.3", Revision: "abc123", GoVersion: "go1.27"}, "pod-1", reg)
	return s, reg, &logs
}

func get(t *testing.T, h http.Handler, method, path string) *httptest.ResponseRecorder {
	t.Helper()
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequestWithContext(t.Context(), method, path, nil))
	return rec
}

func TestEndpoints(t *testing.T) {
	s, _, _ := newTestServer(t)
	tests := []struct {
		method, path string
		code         int
		body         string
	}{
		{http.MethodGet, "/", http.StatusOK, `"message":"golden-k8 reference service"`},
		{http.MethodGet, "/healthz", http.StatusOK, `"status":"ok"`},
		{http.MethodGet, "/readyz", http.StatusOK, `"status":"ready"`},
		{http.MethodGet, "/metrics", http.StatusOK, "reference_build_info"},
		{http.MethodGet, "/nope", http.StatusNotFound, ""},
		{http.MethodPost, "/", http.StatusMethodNotAllowed, ""},
	}
	for _, tt := range tests {
		t.Run(tt.method+" "+tt.path, func(t *testing.T) {
			rec := get(t, s.Handler(), tt.method, tt.path)
			if rec.Code != tt.code {
				t.Fatalf("status = %d, want %d", rec.Code, tt.code)
			}
			if !strings.Contains(rec.Body.String(), tt.body) {
				t.Fatalf("body %q does not contain %q", rec.Body.String(), tt.body)
			}
		})
	}
}

func TestRootBody(t *testing.T) {
	s, _, _ := newTestServer(t)
	rec := get(t, s.Handler(), http.MethodGet, "/")

	if ct := rec.Header().Get("Content-Type"); ct != "application/json" {
		t.Fatalf("Content-Type = %q", ct)
	}
	var body struct {
		Pod   string    `json:"pod"`
		Build BuildInfo `json:"build"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}
	if body.Pod != "pod-1" || body.Build.Version != "1.2.3" || body.Build.Revision != "abc123" {
		t.Fatalf("unexpected body: %+v", body)
	}
}

func TestReadinessFlips(t *testing.T) {
	s, _, _ := newTestServer(t)
	s.SetReady(false)
	if rec := get(t, s.Handler(), http.MethodGet, "/readyz"); rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("not ready: status = %d, want 503", rec.Code)
	}
	if rec := get(t, s.Handler(), http.MethodGet, "/healthz"); rec.Code != http.StatusOK {
		t.Fatalf("liveness must stay up during shutdown: status = %d", rec.Code)
	}
	s.SetReady(true)
	if rec := get(t, s.Handler(), http.MethodGet, "/readyz"); rec.Code != http.StatusOK {
		t.Fatalf("ready again: status = %d, want 200", rec.Code)
	}
}

func TestRequestMetrics(t *testing.T) {
	s, reg, _ := newTestServer(t)
	for range 3 {
		get(t, s.Handler(), http.MethodGet, "/")
	}
	get(t, s.Handler(), http.MethodGet, "/nope")

	want := `
# HELP reference_http_requests_total HTTP requests by handler, method and status code.
# TYPE reference_http_requests_total counter
reference_http_requests_total{code="200",handler="chain",method="get"} 0
reference_http_requests_total{code="200",handler="healthz",method="get"} 0
reference_http_requests_total{code="200",handler="root",method="get"} 3
reference_http_requests_total{code="200",handler="other",method="get"} 0
reference_http_requests_total{code="200",handler="readyz",method="get"} 0
reference_http_requests_total{code="404",handler="other",method="get"} 1
`
	if err := testutil.GatherAndCompare(reg, strings.NewReader(want), "reference_http_requests_total"); err != nil {
		t.Fatal(err)
	}
	if n, err := testutil.GatherAndCount(reg, "reference_http_request_duration_seconds"); err != nil || n != 5 {
		t.Fatalf("duration series = %d (err %v), want 4 (one per handler)", n, err)
	}
}

func TestAccessLog(t *testing.T) {
	s, _, logs := newTestServer(t)
	get(t, s.Handler(), http.MethodGet, "/")
	get(t, s.Handler(), http.MethodGet, "/healthz")

	lines := strings.Split(strings.TrimSpace(logs.String()), "\n")
	if len(lines) != 2 {
		t.Fatalf("got %d log lines, want 2:\n%s", len(lines), logs.String())
	}
	var first, second map[string]any
	if err := json.Unmarshal([]byte(lines[0]), &first); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal([]byte(lines[1]), &second); err != nil {
		t.Fatal(err)
	}
	if first["level"] != "INFO" || first["path"] != "/" || first["status"] != float64(200) {
		t.Fatalf("reference log line: %v", first)
	}
	if second["level"] != "DEBUG" {
		t.Fatalf("probe requests should log at debug: %v", second)
	}
}

func TestMetricsEndpointServesRuntimeCollectors(t *testing.T) {
	s, _, _ := newTestServer(t)
	rec := get(t, s.Handler(), http.MethodGet, "/metrics")
	body, _ := io.ReadAll(rec.Body)
	for _, name := range []string{"go_goroutines", "process_resident_memory_bytes", "reference_build_info{"} {
		if !bytes.Contains(body, []byte(name)) {
			t.Errorf("/metrics is missing %s", name)
		}
	}
}

func TestChain(t *testing.T) {
	// Without an upstream: just this instance.
	s, _, _ := newTestServer(t)
	rec := get(t, s.Handler(), http.MethodGet, "/chain")
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"service":"reference"`) {
		t.Fatalf("no upstream: %d %s", rec.Code, rec.Body.String())
	}

	// Two instances in a chain: the answer nests the upstream's.
	upstream := httptest.NewServer(New(slog.New(slog.DiscardHandler), BuildInfo{}, "pod-2",
		prometheus.NewRegistry(), WithChain("api", "")).Handler())
	defer upstream.Close()
	front := New(slog.New(slog.DiscardHandler), BuildInfo{}, "pod-1", prometheus.NewRegistry(), WithChain("web", upstream.URL+"/"))
	rec = get(t, front.Handler(), http.MethodGet, "/chain")
	var body struct {
		Service  string `json:"service"`
		Upstream struct {
			Service string `json:"service"`
			Pod     string `json:"pod"`
		} `json:"upstream"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}
	if rec.Code != http.StatusOK || body.Service != "web" || body.Upstream.Service != "api" || body.Upstream.Pod != "pod-2" {
		t.Fatalf("chain: %d %s", rec.Code, rec.Body.String())
	}
}

func TestChainUpstreamDown(t *testing.T) {
	down := httptest.NewServer(http.NotFoundHandler())
	url := down.URL
	down.Close() // nothing listens there any more

	s := New(slog.New(slog.DiscardHandler), BuildInfo{}, "pod-1", prometheus.NewRegistry(), WithChain("web", url))
	rec := get(t, s.Handler(), http.MethodGet, "/chain")
	if rec.Code != http.StatusBadGateway || !strings.Contains(rec.Body.String(), `"error"`) {
		t.Fatalf("down upstream: %d %s", rec.Code, rec.Body.String())
	}

	// An upstream that answers with a non-OK code is also a 502.
	notFound := httptest.NewServer(http.NotFoundHandler())
	defer notFound.Close()
	s = New(slog.New(slog.DiscardHandler), BuildInfo{}, "pod-1", prometheus.NewRegistry(), WithChain("web", notFound.URL))
	if rec := get(t, s.Handler(), http.MethodGet, "/chain"); rec.Code != http.StatusBadGateway {
		t.Fatalf("404 upstream: %d %s", rec.Code, rec.Body.String())
	}
}
