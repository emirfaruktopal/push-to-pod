package main

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
)

func get(handler http.Handler, path string) *httptest.ResponseRecorder {
	recorder := httptest.NewRecorder()
	handler.ServeHTTP(recorder, httptest.NewRequest(http.MethodGet, path, nil))
	return recorder
}

func TestPageShowsVersionAndHostname(t *testing.T) {
	var ready atomic.Bool
	response := get(newHandler("pod-1", &ready), "/")

	if response.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", response.Code)
	}
	for _, want := range []string{version, "pod-1"} {
		if !strings.Contains(response.Body.String(), want) {
			t.Errorf("page does not contain %q", want)
		}
	}
}

func TestReadinessFollowsStateWhileLivenessStaysHealthy(t *testing.T) {
	var ready atomic.Bool
	handler := newHandler("pod-1", &ready)

	for _, test := range []struct {
		ready     bool
		readyCode int
	}{
		{false, http.StatusServiceUnavailable},
		{true, http.StatusOK},
	} {
		ready.Store(test.ready)
		if code := get(handler, "/readyz").Code; code != test.readyCode {
			t.Errorf("ready=%t: /readyz = %d, want %d", test.ready, code, test.readyCode)
		}
		if code := get(handler, "/healthz").Code; code != http.StatusOK {
			t.Errorf("ready=%t: /healthz = %d, want 200", test.ready, code)
		}
	}
}

func TestMetricsCountPageRequests(t *testing.T) {
	var ready atomic.Bool
	handler := newHandler("pod-1", &ready)
	get(handler, "/")
	get(handler, "/healthz")

	body := get(handler, "/metrics").Body.String()
	for _, want := range []string{
		`app_build_info{version="` + version + `"} 1`,
		`http_request_duration_seconds_count{code="200",method="get"} 1`,
	} {
		if !strings.Contains(body, want) {
			t.Errorf("metrics do not contain %q", want)
		}
	}
}

func TestUnknownPathReturnsNotFound(t *testing.T) {
	var ready atomic.Bool
	if code := get(newHandler("pod-1", &ready), "/missing").Code; code != http.StatusNotFound {
		t.Errorf("status = %d, want 404", code)
	}
}
