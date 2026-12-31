package login

import (
	"errors"
	"time"
)

const (
	windowTimeout = 30 * time.Second
	answerTimeout = 30 * time.Second
)

var ErrRejected = errors.New("this Mac did not accept the password")

type request struct {
	Name     string    `json:"name"`
	Password string    `json:"password"`
	Before   time.Time `json:"before"`
}
