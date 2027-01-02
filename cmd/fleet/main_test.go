package main

import "testing"

func TestJoinLinks(t *testing.T) {
	agent := "fleet://enroll?addr=100.64.0.1%3A7443&spki=agentSPKI&token=agentToken"
	tests := []struct{ name, agent, watcher, want string }{
		{"agent alone", agent, "", agent},
		{"with the watcher", agent, "fleet://enroll?addr=100.64.0.1%3A7444&kind=watcher&spki=watchSPKI&token=watchToken", agent + "&waddr=100.64.0.1%3A7444&wspki=watchSPKI&wtoken=watchToken"},
		{"agent that adds a watcher", agent + "&kind=watcher&waddr=100.64.0.9%3A7444&wspki=other&wtoken=other", "", agent},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got, err := joinLinks(tt.agent, tt.watcher); err != nil || got != tt.want {
				t.Errorf("got  %s, %v\nwant %s", got, err, tt.want)
			}
		})
	}
}
