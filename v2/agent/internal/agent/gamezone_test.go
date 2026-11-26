package agent

import (
	"strings"
	"testing"
)

func TestGamezoneEligibility(t *testing.T) {
	cases := []struct {
		name, goos, edition, id string
		hv, gpup, want          bool
		reason                  string
	}{
		{"pro ready", "windows", "Windows 11 Pro", "Professional", true, true, true, ""},
		{"enterprise ready", "windows", "Windows 10 Enterprise", "Enterprise", true, true, true, ""},
		{"education N ready", "windows", "Windows 11 Education N", "EducationN", true, true, true, ""},
		{"linux", "linux", "", "", false, false, false, "needs Windows"},
	}
	for _, c := range cases {
		got := evaluateGamezone(c.goos, c.edition, c.id, c.hv, c.gpup)
		if got.Eligible != c.want {
			t.Errorf("%s: eligible=%v, want %v (%v)", c.name, got.Eligible, c.want, got.Reasons)
		}
		if c.reason != "" && !strings.Contains(strings.Join(got.Reasons, " "), c.reason) {
			t.Errorf("%s: reasons %q missing %q", c.name, got.Reasons, c.reason)
		}
		if c.want && len(got.Reasons) != 0 {
			t.Errorf("%s: eligible but has reasons %q", c.name, got.Reasons)
		}
	}
}

func TestHomeStillGetsAllReasons(t *testing.T) {
	got := evaluateGamezone("windows", "Windows 10 Home", "Core", false, false)
	if len(got.VMReasons) != 3 {
		t.Fatalf("want 3 VM-mode reasons for a bare Home machine, got %q", got.VMReasons)
	}
}

// Since v0.0.1 every Windows 10/11 PC can host: VM mode when Hyper-V can share the GPU, else the
// player-account mode, with the reasons VM mode isn't available kept for the host app.
func TestGamezoneModes(t *testing.T) {
	cases := []struct {
		name, edition, id string
		hv, gpup          bool
		mode, vmReason    string
	}{
		{"pro ready", "Windows 11 Pro", "Professional", true, true, "vm", ""},
		{"home", "Windows 11 Home Single Language", "CoreSingleLanguage", false, false, "account", "needs Windows Pro"},
		{"pro without hyper-v", "Windows 11 Pro", "Professional", false, false, "account", "Hyper-V isn't turned on"},
		{"pro, gpu not partitionable", "Windows 11 Pro", "Professional", true, false, "account", "can't share this GPU"},
	}
	for _, c := range cases {
		got := evaluateGamezone("windows", c.edition, c.id, c.hv, c.gpup)
		if !got.Eligible || got.Mode != c.mode || len(got.Reasons) != 0 {
			t.Errorf("%s: got eligible=%v mode=%q reasons=%q, want mode %q", c.name, got.Eligible, got.Mode, got.Reasons, c.mode)
		}
		if c.vmReason != "" && !strings.Contains(strings.Join(got.VMReasons, " "), c.vmReason) {
			t.Errorf("%s: vm reasons %q missing %q", c.name, got.VMReasons, c.vmReason)
		}
	}
}
