package handlers

import (
	"bytes"
	"image"
	"image/jpeg"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// The phone reports creation dates in its own timezone, here +08:00.
func TestUploadStatesCaptureTimeOfImage(t *testing.T) {
	for _, test := range []struct {
		name, created string
		tags          []string
		want          string
	}{
		{"taken in another timezone", "2018-08-29T09:00:00+08:00",
			[]string{"-DateTimeOriginal=2018:08:29 10:00:00"}, "2018:08:29 10:00:00+09:00"},
		{"taken west of UTC", "2018-08-29T22:30:00+08:00",
			[]string{"-DateTimeOriginal=2018:08:29 07:30:00"}, "2018:08:29 07:30:00-07:00"},
		{"taken in UTC", "2018-12-29T20:00:00+08:00",
			[]string{"-DateTimeOriginal=2018:12:29 12:00:00"}, "2018:12:29 12:00:00+00:00"},
		{"saved moments later", "2018-08-29T09:00:36+08:00",
			[]string{"-DateTimeOriginal=2018:08:29 10:00:00"}, "2018:08:29 10:00:00+09:00"},
		{"with sub-seconds", "2018-08-29T09:00:00+08:00",
			[]string{"-DateTimeOriginal=2018:08:29 10:00:00", "-SubSecTimeOriginal=123"}, "2018:08:29 10:00:00.123+09:00"},
		{"only a digitized date", "2018-08-29T09:00:00+08:00",
			[]string{"-CreateDate=2018:08:29 10:00:00"}, "2018:08:29 10:00:00+09:00"},
		{"empty location", "2018-08-29T09:00:00+08:00",
			[]string{"-DateTimeOriginal=2018:08:29 10:00:00", "-GPSLatitude=0", "-GPSLongitude=0"}, "2018:08:29 10:00:00+09:00"},
		{"no capture date", "2018-08-29T09:00:00+08:00", nil, "2018:08:29 09:00:00+08:00"},
		{"states its offset", "2018-08-29T09:00:00+08:00",
			[]string{"-DateTimeOriginal=2018:08:29 10:00:00", "-OffsetTimeOriginal=+09:00"}, ""},
		{"states its offset in XMP", "2018-08-29T09:00:00+08:00",
			[]string{"-XMP-exif:DateTimeOriginal=2018:08:29 10:00:00+09:00"}, ""},
		{"states its offset in another XMP date", "2018-08-29T10:00:00+08:00",
			[]string{"-EXIF:DateTimeOriginal=2018:08:29 10:00:00", "-XMP-xmp:CreateDate=2018:08:29 10:00:00+09:00"}, ""},
		{"has a location", "2018-08-29T09:00:00+08:00",
			[]string{"-DateTimeOriginal=2018:08:29 10:00:00", "-GPSLatitude=35.68", "-GPSLatitudeRef=N", "-GPSLongitude=139.76", "-GPSLongitudeRef=E"}, ""},
		{"date changed in Photos", "2020-01-01T12:07:00+08:00",
			[]string{"-DateTimeOriginal=2018:08:29 10:00:00"}, ""},
		{"creation date unknown", "",
			[]string{"-DateTimeOriginal=2018:08:29 10:00:00"}, ""},
	} {
		t.Run(test.name, func(t *testing.T) {
			photo := newJPEG(t, test.tags...)
			temp := t.TempDir()
			t.Setenv("TMPDIR", temp)
			fake, immich := newFakeImmich(t)
			defer immich.Close()

			req := httptest.NewRequest(http.MethodPost, "/api/assets/background", bytes.NewReader(photo))
			req.Header.Set("X-Filename", "IMG_1.JPG")
			if test.created != "" {
				req.Header.Set("X-File-Created-At", test.created)
			}
			BackgroundUploadHandler(immich.URL).ServeHTTP(httptest.NewRecorder(), req)
			upload := <-fake.uploads

			// A changed file would no longer match its copy in Immich.
			if upload["file"] != string(photo) {
				t.Fatal("file bytes changed")
			}
			if got := captureDate(t, upload["sidecar"]); got != test.want {
				t.Fatalf("capture time = %q, want %q", got, test.want)
			}
			if test.want != "" && upload["sidecarName"] != "IMG_1.JPG.xmp" {
				t.Fatalf("sidecar name = %q", upload["sidecarName"])
			}
			if left, _ := os.ReadDir(temp); len(left) != 0 {
				t.Fatalf("temporary files left behind: %v", left)
			}
		})
	}
}

func TestUploadStatesCaptureTimeOfScreenshot(t *testing.T) {
	screenshot, err := os.ReadFile(filepath.Join("..", "..", "docs", "screenshots", "settings.PNG"))
	if err != nil {
		t.Fatal(err)
	}
	fake, immich := newFakeImmich(t)
	defer immich.Close()

	req := httptest.NewRequest(http.MethodPost, "/api/assets/background", bytes.NewReader(screenshot))
	req.Header.Set("X-Filename", "IMG_5805.PNG")
	req.Header.Set("X-File-Created-At", "2026-01-06T07:50:11Z")
	BackgroundUploadHandler(immich.URL).ServeHTTP(httptest.NewRecorder(), req)
	upload := <-fake.uploads

	if upload["file"] != string(screenshot) {
		t.Fatal("file bytes changed")
	}
	if got := captureDate(t, upload["sidecar"]); got != "2026:01:06 15:50:11+08:00" {
		t.Fatalf("capture time = %q", got)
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

func newJPEG(t *testing.T, tags ...string) []byte {
	t.Helper()
	path := filepath.Join(t.TempDir(), "photo.jpg")
	var content bytes.Buffer
	if err := jpeg.Encode(&content, image.NewGray(image.Rect(0, 0, 8, 8)), nil); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, content.Bytes(), 0o600); err != nil {
		t.Fatal(err)
	}
	if len(tags) > 0 {
		args := append([]string{"-q", "-overwrite_original"}, tags...)
		if output, err := exec.Command("exiftool", append(args, path)...).CombinedOutput(); err != nil {
			t.Fatalf("exiftool: %v: %s", err, output)
		}
	}
	photo, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return photo
}

// captureDate reads a sidecar with ExifTool, like Immich does.
func captureDate(t *testing.T, sidecar string) string {
	t.Helper()
	if sidecar == "" {
		return ""
	}
	path := filepath.Join(t.TempDir(), "sidecar.xmp")
	if err := os.WriteFile(path, []byte(sidecar), 0o600); err != nil {
		t.Fatal(err)
	}
	output, err := exec.Command("exiftool", "-s3", "-DateTimeOriginal", path).Output()
	if err != nil {
		t.Fatal(err)
	}
	return strings.TrimSpace(string(output))
}
