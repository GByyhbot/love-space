package service

import (
	"os"
	"path/filepath"
	"testing"
)

func TestReleaseDefaultsAndAPKTargets(t *testing.T) {
	previousWeb, previousBuild, previousAPK := releaseWeb, releaseBuild, releaseAPK
	t.Cleanup(func() { releaseWeb, releaseBuild, releaseAPK = previousWeb, previousBuild, previousAPK })
	dir := t.TempDir()
	t.Setenv("STATIC_DIR", dir)
	for _, key := range []string{"LOVE_VERSION", "LOVE_BUILD", "LOVE_APK_VERSION", "APK_GITHUB_REPO", "APK_ASSET_NAME", "APK_PROXY_PREFIX"} {
		t.Setenv(key, "")
	}
	if apkVersion() != "0.0.0" {
		t.Fatal("unversioned developer default changed")
	}
	releaseWeb, releaseBuild, releaseAPK = "4.1.0", "1234567-20261230", "3.8.7"
	want := "https://github.com/GByyhbot/love-space/releases/download/app-v3.8.7/app-arm64-v8a-release.apk"
	t.Setenv("LOVE_APK_VERSION", "  ")
	if APKDownloadURL(0) != want || APKDownloadURL(1) != want {
		t.Fatal("blank environment erased embedded version")
	}
	t.Setenv("APK_PROXY_PREFIX", "https://mirror.example/")
	if APKDownloadURL(0) != "https://mirror.example/"+want || APKDownloadURL(1) != want {
		t.Fatal("direct/proxy mismatch")
	}
	if err := os.WriteFile(filepath.Join(dir, "lovespace.apk"), []byte("fixture"), 0600); err != nil {
		t.Fatal(err)
	}
	if APKDownloadURL(0) != "/static/lovespace.apk?v=3.8.7" || APKDownloadURL(1) != want {
		t.Fatal("local/direct priority changed")
	}
	t.Setenv("LOVE_APK_VERSION", " v4.0.1-2-gabc ")
	if apkVersion() != "4.0.1" {
		t.Fatal("runtime override not normalized")
	}
}
