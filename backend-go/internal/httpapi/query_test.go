package httpapi

import (
	"encoding/json"
	"net/http/httptest"
	"testing"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
)

func TestNumericQueryValidation(t *testing.T) {
	for _, raw := range []string{"4", " 4 ", "4.0", " +4.000 "} {
		q := map[string][]string{"n": {"x", raw}}
		if n, ok := parseQueryInt(q, "n", 0); !ok || n != 4 {
			t.Errorf("int %q = %d, %t", raw, n, ok)
		}
		if n, ok := parseQueryFloat(q, "n", 0); !ok || n != 4 {
			t.Errorf("float %q = %g, %t", raw, n, ok)
		}
	}
	for _, raw := range []string{"4_0", " +0_4_0.00 "} {
		if n, ok := parseQueryInt(map[string][]string{"n": {raw}}, "n", 0); !ok || n != 40 {
			t.Errorf("int %q = %d, %t", raw, n, ok)
		}
	}
	for _, raw := range []string{" ", "x", "4.", "4.1", "4.00000000000000001", "4e0", "4.0.0",
		"_4", "4_", "4__0", "+_4", "4_.0", "4.0_0"} {
		if _, ok := parseQueryInt(map[string][]string{"n": {raw}}, "n", 0); ok {
			t.Errorf("accepted invalid int %q", raw)
		}
	}
}

func TestRecordValidationDeclarationOrder(t *testing.T) {
	r := httptest.NewRequest("GET", "/api/records?limit=x&include_album_only=x&before=x", nil)
	w := httptest.NewRecorder()
	new(Server).handleListRecords(w, r)
	var got model.ValidationErrorResponse
	if err := json.Unmarshal(w.Body.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	if w.Code != 422 || got.Detail != "数量上限必须是数字（共 3 处需要修正）" || len(got.Errors) != 3 {
		t.Fatalf("unexpected response %d %s", w.Code, w.Body)
	}
	for i, key := range []string{"limit", "before", "include_album_only"} {
		if loc := got.Errors[i].Loc; len(loc) != 2 || loc[0] != "query" || loc[1] != key {
			t.Errorf("error %d location = %v, want query %s", i, loc, key)
		}
	}
}
