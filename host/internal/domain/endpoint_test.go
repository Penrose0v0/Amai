package domain

import "testing"

func TestIsOnDeviceURL(t *testing.T) {
	for raw, want := range map[string]bool{
		"http://localhost:11434/v1":    true,
		"http://LOCALHOST:8080":        true,
		"http://127.0.0.1:8080/v1":     true,
		"http://127.1.2.3/v1":          true,
		"http://[::1]:11434/v1":        true,
		"https://api.openai.com/v1":    false,
		"http://192.168.1.10:11434/v1": false,
		"http://10.0.0.2/v1":           false,
		"http://my-mac.local:11434/v1": false,
		"http://localhost.evil.com/v1": false,
		"localhost:11434":              false,
		"not a url":                    false,
		"":                             false,
	} {
		if got := IsOnDeviceURL(raw); got != want {
			t.Errorf("%q: got %v, want %v", raw, got, want)
		}
	}
}
