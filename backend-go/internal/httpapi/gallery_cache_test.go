package httpapi

import (
	"bytes"
	"database/sql"
	"testing"
)

func TestGalleryInvalidation(t *testing.T) {
	fx := setupFixture(t, false, false)
	db, err := sql.Open("sqlite", fx.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	exec := func(q string) {
		t.Helper()
		if _, err := db.Exec(q); err != nil {
			t.Fatal(err)
		}
	}
	exec(`PRAGMA journal_mode=WAL;DELETE FROM records WHERE id='p_album_only'`)
	exec(`CREATE TABLE app_state(key TEXT PRIMARY KEY,value INTEGER);
CREATE TABLE user_revisions(user_id TEXT PRIMARY KEY,value INTEGER);
INSERT INTO app_state VALUES('overview_revision',1);
INSERT INTO user_revisions VALUES('uA',1);`)
	for _, op := range []string{"insert", "update", "delete"} {
		exec("CREATE TRIGGER revision_overview_records_" + op + " AFTER " + op + " ON records BEGIN UPDATE app_state SET value=value+1; END;")
		exec("CREATE TRIGGER revision_media_" + op + "_private AFTER " + op + " ON media BEGIN UPDATE user_revisions SET value=value+1; END;")
	}
	srv, st := startTestServer(t, fx.dir, false)
	if _, ok := st.PhotoVersion(t.Context()); !ok {
		t.Fatal("expected version counters")
	}
	check := func(token, path, fragment string, want bool) {
		t.Helper()
		resp, b := doReq(t, srv, "GET", path, token)
		if resp.StatusCode != 200 || bytes.Contains(b, []byte(fragment)) != want {
			t.Fatalf("%s: %d %s", path, resp.StatusCode, b)
		}
	}
	check(fx.tokenB, "/api/photos", "img2.png", true)
	check(fx.tokenB, "/api/photos/map", "img2.png", false)
	check(fx.tokenB, "/api/photos?sort=taken&limit=1", "img2.png", false)
	check(fx.tokenB, "/api/photos", "img2.png", true)
	exec(`UPDATE media SET name='changed.png' WHERE id='m2'`)
	check(fx.tokenB, "/api/photos", "changed.png", true)
	exec(`UPDATE records SET body='{"lock_mode":"personal"}' WHERE id='alb_normal'`)
	check(fx.tokenB, "/api/photos", "changed.png", false)
	check(fx.tokenA, "/api/photos?album=alb_normal", "changed.png", true)
	check(fx.tokenB, "/api/photos?album=alb_normal", "changed.png", false)
	exec(`UPDATE records SET body='{}' WHERE id='alb_normal'`)
	check(fx.tokenB, "/api/photos", "changed.png", true)
	exec(`DELETE FROM records WHERE id='p_normal'`)
	check(fx.tokenB, "/api/photos", "changed.png", false)
	exec("DROP TRIGGER revision_media_update_private;UPDATE media SET name='uncached.jpg' WHERE id='m1'")
	if _, ok := st.PhotoVersion(t.Context()); ok {
		t.Fatal("incomplete trigger set")
	}
	check(fx.tokenB, "/api/photos", "uncached.jpg", true)
}
