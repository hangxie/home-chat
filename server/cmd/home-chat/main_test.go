package main

import (
	"context"
	"io"
	"net"
	"net/http"
	"testing"
	"time"
)

func TestServeDrainsHTTP(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	started, release, sockets := make(chan struct{}), make(chan struct{}), make(chan struct{})
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		close(started)
		select {
		case <-release:
			io.WriteString(w, "finished")
		case <-r.Context().Done():
		}
	})}
	done := make(chan error, 1)
	go func() {
		done <- serve(ctx, srv, ln, func(context.Context) error { close(sockets); return nil }, 10*time.Second)
	}()
	result := make(chan string, 1)
	go func() {
		resp, err := http.Get("http://" + ln.Addr().String())
		if err != nil {
			result <- err.Error()
			return
		}
		defer resp.Body.Close()
		data, _ := io.ReadAll(resp.Body)
		result <- string(data)
	}()
	timeout := time.After(5 * time.Second)
	select {
	case <-started:
	case <-timeout:
		t.Fatal("request not started")
	}
	cancel()
	select {
	case <-sockets:
	case <-timeout:
		t.Fatal("socket shutdown not called")
	}
	select {
	case <-done:
		t.Fatal("exited before HTTP drained")
	case <-time.After(30 * time.Millisecond):
	}
	close(release)
	if got := <-result; got != "finished" {
		t.Fatal(got)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}

func TestSignalShutdownTimeout(t *testing.T) {
	for _, overrun := range []bool{true, false} {
		ln, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		ctx, cancel := context.WithCancel(t.Context())
		cancel()
		err = serve(ctx, &http.Server{}, ln, func(drain context.Context) error {
			if overrun {
				<-drain.Done()
			}
			return context.DeadlineExceeded
		}, 50*time.Millisecond)
		if overrun && err != nil {
			t.Fatalf("shutdown deadline reported as server failure: %v", err)
		}
		if !overrun && err == nil {
			t.Fatal("unrelated timeout was suppressed")
		}
	}
}
