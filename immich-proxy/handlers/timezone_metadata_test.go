package handlers

import (
	"bytes"
	"crypto/sha1"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

var imageWithoutOffset = filepath.Join("..", "..", "docs", "screenshots", "settings.PNG")

func TestAddTimezoneOffsetIfMissing(t *testing.T) {
	updated := filepath.Join(t.TempDir(), "updated")
	changed, err := addTimezoneOffsetIfMissing(imageWithoutOffset, updated, "+08:00")
	if err != nil {
		t.Fatal(err)
	}
	if !changed {
		t.Fatal("expected missing OffsetTimeOriginal to be added")
	}
	if offset := readOffset(t, updated); offset != "+08:00" {
		t.Fatalf("offset = %q, want +08:00", offset)
	}

	changed, err = addTimezoneOffsetIfMissing(updated, filepath.Join(t.TempDir(), "again"), "+09:00")
	if err != nil {
		t.Fatal(err)
	}
	if changed {
		t.Fatal("expected existing OffsetTimeOriginal to be preserved")
	}
}

func TestUploadAddsTimezoneOffsetAndSourceChecksum(t *testing.T) {
	original, err := os.ReadFile(imageWithoutOffset)
	if err != nil {
		t.Fatal(err)
	}
	temp := t.TempDir()
	t.Setenv("TMPDIR", temp)
	fake, immich := newFakeImmich(t)
	defer immich.Close()

	req := httptest.NewRequest(http.MethodPost, "/api/assets/background", bytes.NewReader(original))
	req.Header.Set("X-Filename", "IMG_5805.PNG")
	req.Header.Set("X-Timezone-Offset", "+08:00")
	BackgroundUploadHandler(immich.URL).ServeHTTP(httptest.NewRecorder(), req)
	upload := <-fake.uploads

	stored := filepath.Join(t.TempDir(), "stored")
	if err := os.WriteFile(stored, []byte(upload["file"]), 0o600); err != nil {
		t.Fatal(err)
	}
	if offset := readOffset(t, stored); offset != "+08:00" {
		t.Fatalf("offset = %q, want +08:00", offset)
	}
	checksum := sha1.Sum(original)
	if want := `"sourceChecksum":"` + hex.EncodeToString(checksum[:]) + `"`; !strings.Contains(upload["metadata"], want) {
		t.Fatalf("metadata = %s, want %s", upload["metadata"], want)
	}
	if left, _ := os.ReadDir(temp); len(left) != 0 {
		t.Fatalf("temporary files left behind: %v", left)
	}
}

func TestExtractMetadataForwardsAdjustmentTime(t *testing.T) {
	r := httptest.NewRequest("POST", "/api/assets/background", nil)
	r.Header.Set("X-iCloud-Id", "cloud-1")
	r.Header.Set("X-Adjustment-Time", "2023-11-14T22:13:20Z")

	head, _, _, err := multipartEnvelope(extractMetadata(r))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(head), `"adjustmentTime":"2023-11-14T22:13:20Z"`) {
		t.Fatal("expected adjustment time in mobile-app metadata")
	}
}

func readOffset(t *testing.T, path string) string {
	t.Helper()
	output, err := exec.Command("exiftool", "-s3", "-OffsetTimeOriginal", path).Output()
	if err != nil {
		t.Fatal(err)
	}
	return strings.TrimSpace(string(output))
}
