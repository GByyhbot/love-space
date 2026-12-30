package httpapi

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestBatch5EStaticAndPoseGallery(t *testing.T) {
	staticDir := t.TempDir()
	poseDir := t.TempDir()
	_ = os.WriteFile(filepath.Join(staticDir, "app.js"), []byte("console.log('ok')"), 0o644)
	_ = os.WriteFile(filepath.Join(staticDir, "index.html"), []byte("<html><body>static-index</body></html>"), 0o644)
	_ = os.WriteFile(filepath.Join(poseDir, "index.html"), []byte("<html><head><title>Pose</title></head><body>Hi</body></html>"), 0o644)
	_ = os.MkdirAll(filepath.Join(poseDir, "assets"), 0o755)
	_ = os.WriteFile(filepath.Join(poseDir, "assets", "bundle.js"), []byte("/*b*/"), 0o644)
	_ = os.MkdirAll(filepath.Join(poseDir, "data"), 0o755)
	_ = os.WriteFile(filepath.Join(poseDir, "data", "pose-zh.json"), []byte("[]"), 0o644)

	t.Setenv("STATIC_DIR", staticDir)
	t.Setenv("POSE_GALLERY_DIR", poseDir)

	f := setupFixture(t, false, false)
	srv, _ := startTestServer(t, f.dir, false)

	// /static/* including index.html (must return 200, NOT 301 ./ redirect)
	rs, bs := doReqWithHeaders(t, srv, "GET", "/static/app.js", "", nil, nil)
	if rs.StatusCode != 200 || string(bs) != "console.log('ok')" {
		t.Fatalf("/static/app.js failed: %d %s", rs.StatusCode, bs)
	}
	rsi, bsi := doReqWithHeaders(t, srv, "GET", "/static/index.html", "", nil, nil)
	if rsi.StatusCode != 200 || !strings.Contains(string(bsi), "static-index") {
		t.Fatalf("/static/index.html expected 200, got %d %s", rsi.StatusCode, bsi)
	}
	// Traversal rejected
	rt, _ := doReqWithHeaders(t, srv, "GET", "/static/../secret.key", "", nil, nil)
	if rt.StatusCode != 404 && rt.StatusCode != 400 {
		t.Fatalf("traversal expected 404/400, got %d", rt.StatusCode)
	}
	// /pose-gallery and SPA deep-link inject _POSE_AI_BOOT with no-store
	for _, p := range []string{"/pose-gallery", "/pose-gallery/", "/pose-gallery/poses"} {
		rp, bp := doReqWithHeaders(t, srv, "GET", p, "", nil, nil)
		if rp.StatusCode != 200 || rp.Header.Get("Cache-Control") != "no-store" || !strings.Contains(string(bp), "pose_atlas_api_config_v3") {
			t.Fatalf("%s failed: %d cc=%s len=%d", p, rp.StatusCode, rp.Header.Get("Cache-Control"), len(bp))
		}
	}
	// /pose-gallery missing file with extension -> 404
	rm, _ := doReqWithHeaders(t, srv, "GET", "/pose-gallery/missing.js", "", nil, nil)
	if rm.StatusCode != 404 {
		t.Fatalf("missing asset expected 404, got %d", rm.StatusCode)
	}
	// /assets/* and /data/*
	ra, ba := doReqWithHeaders(t, srv, "GET", "/assets/bundle.js", "", nil, nil)
	if ra.StatusCode != 200 || string(ba) != "/*b*/" {
		t.Fatalf("/assets/bundle.js failed: %d %s", ra.StatusCode, ba)
	}
	rd, bd := doReqWithHeaders(t, srv, "GET", "/data/pose-zh.json", "", nil, nil)
	if rd.StatusCode != 200 || string(bd) != "[]" {
		t.Fatalf("/data/pose-zh.json failed: %d %s", rd.StatusCode, bd)
	}
}
