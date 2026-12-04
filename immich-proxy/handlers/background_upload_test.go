package handlers

import (
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestBackgroundUploadOptionsSelectsNonResumableFallback(t *testing.T) {
	req := httptest.NewRequest(http.MethodOptions, "/api/assets/background", nil)
	response := httptest.NewRecorder()

	BackgroundUploadHandler("http://immich.invalid").ServeHTTP(response, req)

	if response.Code != http.StatusNotImplemented {
		t.Fatalf("expected status %d, got %d", http.StatusNotImplemented, response.Code)
	}
}

func TestBackgroundUploadReturnsImmichAssetIDHeader(t *testing.T) {
	immich := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusCreated)
		_, _ = io.WriteString(w, `{"id":"ef96f635-61c7-4639-9e60-61a11c4bbfba","duplicate":false}`)
	}))
	defer immich.Close()

	req := httptest.NewRequest(http.MethodPost, "/api/assets/background", strings.NewReader("video"))
	req.Header.Set("X-Filename", "clip.mov")
	req.Header.Set("Authorization", "Bearer token")
	response := httptest.NewRecorder()

	BackgroundUploadHandler(immich.URL).ServeHTTP(response, req)

	if response.Code != http.StatusCreated {
		t.Fatalf("expected status %d, got %d", http.StatusCreated, response.Code)
	}
	if got := response.Header().Get(immichAssetIDHeader); got != "ef96f635-61c7-4639-9e60-61a11c4bbfba" {
		t.Fatalf("asset id header = %q", got)
	}
}

// fakeImmich assigns IDs from the upload filename and records link requests.
type fakeImmich struct {
	uploads chan map[string]string
	links   chan string
}

func newFakeImmich(t *testing.T) (*fakeImmich, *httptest.Server) {
	fake := &fakeImmich{uploads: make(chan map[string]string, 4), links: make(chan string, 4)}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPut {
			body, _ := io.ReadAll(r.Body)
			fake.links <- r.URL.Path + " " + string(body)
			w.WriteHeader(http.StatusOK)
			return
		}
		if err := r.ParseMultipartForm(1 << 20); err != nil {
			t.Errorf("parse multipart: %v", err)
			return
		}
		fields := map[string]string{}
		for key, values := range r.MultipartForm.Value {
			fields[key] = values[0]
		}
		fields["filename"] = r.MultipartForm.File["assetData"][0].Filename
		fake.uploads <- fields
		w.WriteHeader(http.StatusCreated)
		_, _ = io.WriteString(w, `{"id":"id-`+fields["filename"]+`","duplicate":false}`)
	}))
	return fake, server
}

func uploadLivePhotoHalf(handler http.HandlerFunc, filename, role string) {
	req := httptest.NewRequest(http.MethodPost, "/api/assets/background", strings.NewReader("data"))
	req.Header.Set("X-Filename", filename)
	req.Header.Set("Authorization", "Bearer token")
	req.Header.Set("X-Live-Photo-Pair-Key", "asset-1")
	req.Header.Set("X-Live-Photo-Role", role)
	handler.ServeHTTP(httptest.NewRecorder(), req)
}

func TestLivePhotoVideoFirstLinksStillAtUpload(t *testing.T) {
	fake, immich := newFakeImmich(t)
	defer immich.Close()
	handler := BackgroundUploadHandler(immich.URL)

	uploadLivePhotoHalf(handler, "IMG_1.MOV", "video")
	if got := (<-fake.uploads)["livePhotoVideoId"]; got != "" {
		t.Fatalf("video sent livePhotoVideoId %q", got)
	}
	uploadLivePhotoHalf(handler, "IMG_1.HEIC", "still")
	if got := (<-fake.uploads)["livePhotoVideoId"]; got != "id-IMG_1.MOV" {
		t.Fatalf("still livePhotoVideoId = %q", got)
	}
	if len(fake.links) != 0 {
		t.Fatalf("unexpected link request: %s", <-fake.links)
	}
}

func TestLivePhotoStillFirstLinksAfterVideo(t *testing.T) {
	fake, immich := newFakeImmich(t)
	defer immich.Close()
	handler := BackgroundUploadHandler(immich.URL)

	uploadLivePhotoHalf(handler, "IMG_1.HEIC", "still")
	if got := (<-fake.uploads)["livePhotoVideoId"]; got != "" {
		t.Fatalf("still sent livePhotoVideoId %q before video", got)
	}
	uploadLivePhotoHalf(handler, "IMG_1.MOV", "video")
	<-fake.uploads
	want := `/api/assets/id-IMG_1.HEIC {"livePhotoVideoId":"id-IMG_1.MOV"}`
	if got := <-fake.links; got != want {
		t.Fatalf("link = %q, want %q", got, want)
	}
}

func TestLivePhotoPairsAreScopedToCredentials(t *testing.T) {
	fake, immich := newFakeImmich(t)
	defer immich.Close()
	handler := BackgroundUploadHandler(immich.URL)

	uploadLivePhotoHalf(handler, "IMG_1.MOV", "video")
	<-fake.uploads
	req := httptest.NewRequest(http.MethodPost, "/api/assets/background", strings.NewReader("data"))
	req.Header.Set("X-Filename", "IMG_1.HEIC")
	req.Header.Set("Authorization", "Bearer other-user")
	req.Header.Set("X-Live-Photo-Pair-Key", "asset-1")
	req.Header.Set("X-Live-Photo-Role", "still")
	handler.ServeHTTP(httptest.NewRecorder(), req)
	if got := (<-fake.uploads)["livePhotoVideoId"]; got != "" {
		t.Fatalf("another user's still linked to video %q", got)
	}
}

func TestLivePhotoPairsAreScopedToAssetVersion(t *testing.T) {
	fake, immich := newFakeImmich(t)
	defer immich.Close()
	handler := BackgroundUploadHandler(immich.URL)

	upload := func(filename, role, version string) {
		req := httptest.NewRequest(http.MethodPost, "/api/assets/background", strings.NewReader("data"))
		req.Header.Set("X-Filename", filename)
		req.Header.Set("Authorization", "Bearer token")
		req.Header.Set("X-Live-Photo-Pair-Key", "asset-1")
		req.Header.Set("X-Live-Photo-Role", role)
		req.Header.Set("X-YAIIU-Asset-Version", version)
		handler.ServeHTTP(httptest.NewRecorder(), req)
	}
	upload("IMG_1.MOV", "video", "v1")
	<-fake.uploads
	upload("IMG_1.HEIC", "still", "v2")
	if got := (<-fake.uploads)["livePhotoVideoId"]; got != "" {
		t.Fatalf("edited still linked to the pre-edit video %q", got)
	}
}
