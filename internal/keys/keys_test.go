package keys_test

import (
	"errors"
	"testing"

	"github.com/gustaferiksson/fleet/internal/fleettest"
	"github.com/gustaferiksson/fleet/internal/keys"
)

func TestAccept(t *testing.T) {
	phoneRead := fleettest.NewSigner(keys.Read, "iPhone")
	phoneAction := fleettest.NewSigner(keys.Action, "iPhone")
	watcher := fleettest.NewSigner(keys.Status, "watcher")
	stranger := fleettest.NewSigner(keys.Action, "stranger")
	current := phoneAction.SignSet(3, phoneRead, phoneAction)

	tampered := phoneAction.SignSet(4, phoneRead, phoneAction)
	tampered.Keys = append(tampered.Keys, stranger.Key)

	mismatchedID := phoneAction.SignSet(4, phoneRead, phoneAction)
	mismatchedID.Keys[0].ID = stranger.Key.ID
	mismatchedID.Signature = phoneAction.Sign(mismatchedID.Message())

	badRole := phoneAction.SignSet(4, phoneRead, phoneAction)
	badRole.Keys[0].Role = "admin"
	badRole.Signature = phoneAction.Sign(badRole.Message())

	wrappedSPKI := phoneAction.SignSet(4, phoneRead, phoneAction)
	wrappedSPKI.Keys[0].SPKI = wrappedSPKI.Keys[0].SPKI[:20] + "\r\n" + wrappedSPKI.Keys[0].SPKI[20:]
	wrappedSPKI.Signature = phoneAction.Sign(wrappedSPKI.Message())

	newline := phoneAction.SignSet(4, phoneRead, phoneAction)
	newline.Keys[0].Label = "iPhone\nevil"
	newline.Signature = phoneAction.Sign(newline.Message())

	tests := []struct {
		name string
		next keys.Set
		ok   bool
	}{
		{"newer, signed by current action key", phoneAction.SignSet(4, phoneRead, phoneAction, watcher), true},
		{"revoking the signer itself", phoneAction.SignSet(4, phoneRead), true},
		{"same version", phoneAction.SignSet(3, phoneRead, phoneAction, watcher), false},
		{"older version", phoneAction.SignSet(2, phoneRead, phoneAction), false},
		{"signed by a read key", phoneRead.SignSet(4, phoneRead, phoneAction), false},
		{"signed by a key only in the new set", stranger.SignSet(4, phoneRead, phoneAction, stranger), false},
		{"keys changed after signing", tampered, false},
		{"id does not match spki", mismatchedID, false},
		{"unknown role", badRole, false},
		{"label with newline", newline, false},
		{"spki with a line break", wrappedSPKI, false},
		{"duplicate key", phoneAction.SignSet(4, phoneRead, phoneAction, phoneAction), false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			err := keys.Accept(current, tt.next)
			if tt.ok && err != nil {
				t.Fatalf("rejected: %v", err)
			}
			if !tt.ok && err == nil {
				t.Fatal("accepted")
			}
		})
	}
}

func TestAcceptStaleIsDistinguishable(t *testing.T) {
	action := fleettest.NewSigner(keys.Action, "iPhone")
	current := action.SignSet(3, action)

	if err := keys.Accept(current, action.SignSet(3, action)); !errors.Is(err, keys.ErrStale) {
		t.Fatalf("got %v, want ErrStale", err)
	}
}

func TestAcceptFromEmptySetNeedsEnrollment(t *testing.T) {
	action := fleettest.NewSigner(keys.Action, "iPhone")

	if err := keys.Accept(keys.Set{}, action.SignSet(1, action)); err == nil {
		t.Fatal("a host without a key set accepted one over PUT")
	}
}

func TestAcceptEnrollment(t *testing.T) {
	read := fleettest.NewSigner(keys.Read, "iPhone")
	action := fleettest.NewSigner(keys.Action, "iPhone")
	outsider := fleettest.NewSigner(keys.Action, "outsider")

	if err := keys.AcceptEnrollment(action.SignSet(1, read, action)); err != nil {
		t.Fatalf("self-signed set rejected: %v", err)
	}
	if err := keys.AcceptEnrollment(action.SignSet(7, read, action)); err != nil {
		t.Fatalf("existing fleet set rejected: %v", err)
	}
	if err := keys.AcceptEnrollment(outsider.SignSet(1, read, action)); err == nil {
		t.Fatal("set signed by a key outside it accepted")
	}
	if err := keys.AcceptEnrollment(read.SignSet(1, read, action)); err == nil {
		t.Fatal("set signed by a read key accepted")
	}
	if err := keys.AcceptEnrollment(action.SignSet(0, read, action)); err == nil {
		t.Fatal("version 0 accepted")
	}
}
