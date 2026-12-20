package main

import "testing"

func TestWithWatcher(t *testing.T) {
	got := withWatcher("fleet://enroll?addr=100.64.0.1%3A7443&spki=agentSPKI&token=agentToken", "fleet://enroll?addr=100.64.0.1%3A7444&kind=watcher&spki=watchSPKI&token=watchToken")
	want := "fleet://enroll?addr=100.64.0.1%3A7443&spki=agentSPKI&token=agentToken&waddr=100.64.0.1%3A7444&wspki=watchSPKI&wtoken=watchToken"
	if got != want {
		t.Errorf("got  %s\nwant %s", got, want)
	}
}
