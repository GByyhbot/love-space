package store

import (
	"database/sql"
	"path/filepath"
	"testing"
)

func TestPhotoLockSnapshot(t *testing.T) {
	path := filepath.Join(t.TempDir(), "love.db")
	writer, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	defer writer.Close()
	if _, err := writer.Exec(`PRAGMA journal_mode=WAL;
        CREATE TABLE records(id TEXT, kind TEXT, author TEXT, body TEXT, created REAL, deleted REAL);
        INSERT INTO records VALUES ('album','album','a','{}',1,NULL)`); err != nil {
		t.Fatal(err)
	}
	db, err := openReadOnlySQLite(path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	ctx := t.Context()
	tx, err := db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	locked, hidden, err := albumLockSets(ctx, tx, "b")
	if err != nil || len(locked) != 0 {
		t.Fatalf("initial state: %v", err)
	}
	// Another connection locks the album and adds a private photo together.
	if _, err := writer.Exec(`BEGIN;
        UPDATE records SET body='{"lock_mode":"personal"}';
        INSERT INTO records VALUES ('post','post','a','{"album":"album","media":["photo"]}',2,NULL);
        COMMIT;`); err != nil {
		t.Fatal(err)
	}
	refs, err := listPostPhotoRefs(ctx, tx, "album", locked, hidden)
	if err != nil || len(refs) != 0 {
		t.Fatalf("mixed lock and post versions: %v %v", refs, err)
	}
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}
	st := Store{mainDB: db}
	refs, _, err = st.VisiblePhotos(ctx, "b", "album")
	if err != nil || len(refs) != 0 {
		t.Fatalf("new snapshot must enforce the lock: %v %v", refs, err)
	}
}
