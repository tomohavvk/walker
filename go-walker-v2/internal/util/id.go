package util

import (
	"crypto/rand"
)

// Alphabet taken from the standard NanoID alphabet (URL-safe, 64 chars).
// 21-char IDs give ~126 bits of entropy, matching the id length used for
// groups on the client side.
const nanoAlphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-_"

// NewID returns a random 21-character NanoID.
func NewID() string {
	const size = 21
	b := make([]byte, size)
	if _, err := rand.Read(b); err != nil {
		// rand.Read never fails on modern platforms; fall back to a
		// deterministic value so the caller still gets a valid string.
		for i := range b {
			b[i] = 0
		}
	}
	out := make([]byte, size)
	for i := 0; i < size; i++ {
		out[i] = nanoAlphabet[b[i]&63]
	}
	return string(out)
}
