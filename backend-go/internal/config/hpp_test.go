package config

import (
	"os"
	"testing"
)

func TestWatchServerHPP(t *testing.T) {
	t.Setenv("DATA_DIR", t.TempDir())
	t.Setenv("WATCH_SERVER_HPP", "")
	for _, tc := range []struct {
		raw     string
		enabled bool
	}{
		{"<absent>", false}, {"0", false}, {" False ", false}, {"OFF", false}, {" no ", false}, {"", true}, {" ", true}, {"1", true}, {"yes", true}, {"custom", true},
	} {
		if tc.raw == "<absent>" {
			if err := os.Unsetenv("WATCH_SERVER_HPP"); err != nil {
				t.Fatal(err)
			}
		} else {
			t.Setenv("WATCH_SERVER_HPP", tc.raw)
		}
		cfg, err := Load()
		if err != nil {
			t.Fatal(err)
		}
		if cfg.WatchServerHPP != tc.enabled {
			t.Errorf("WATCH_SERVER_HPP %q got %t", tc.raw, cfg.WatchServerHPP)
		}
	}
}
