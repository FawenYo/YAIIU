package handlers

import (
	"bufio"
	"bytes"
	"fmt"
	"io"
	"mime/multipart"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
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

// An upload larger than the proxy's memory only works if Immich receives the
// start of the file while the phone is still sending the rest.
func TestBackgroundUploadStreamsFile(t *testing.T) {
	const start, rest = "first half,", "second half"
	startArrived := make(chan struct{})
	received := make(chan string, 1)
	immich := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		reader, err := r.MultipartReader()
		if err != nil {
			t.Errorf("multipart: %v", err)
			return
		}
		for {
			part, err := reader.NextPart()
			if err != nil {
				t.Errorf("file part: %v", err)
				return
			}
			if part.FormName() != "assetData" {
				continue
			}
			buffer := make([]byte, len(start))
			_, _ = io.ReadFull(part, buffer)
			close(startArrived)
			remaining, _ := io.ReadAll(part)
			received <- string(buffer) + string(remaining)
			return
		}
	}))
	defer immich.Close()
	proxy := httptest.NewServer(BackgroundUploadHandler(immich.URL))
	defer proxy.Close()

	body, phone := io.Pipe()
	go func() {
		_, _ = io.WriteString(phone, start)
		select {
		case <-startArrived:
		case <-time.After(5 * time.Second):
			t.Error("Immich received nothing before the upload finished")
		}
		_, _ = io.WriteString(phone, rest)
		phone.Close()
	}()
	req, err := http.NewRequest(http.MethodPost, proxy.URL, body)
	if err != nil {
		t.Fatal(err)
	}
	req.ContentLength = int64(len(start) + len(rest))
	req.Header.Set("X-Filename", "clip.mov")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if got := <-received; got != start+rest {
		t.Fatalf("Immich received %q", got)
	}
}

// Immich must never mistake the part of a file sent before the phone
// disconnected for a complete upload.
func TestInterruptedUploadIsIncompleteAtImmich(t *testing.T) {
	for name, request := range map[string]string{
		"known length":           "X-Filename: clip.mov\r\nContent-Length: 1000\r\n\r\npartial file",
		"unknown length":         "X-Filename: clip.mov\r\nTransfer-Encoding: chunked\r\n\r\nc\r\npartial file\r\n",
		"image without filename": "Content-Length: 1000\r\n\r\npartial file",
	} {
		t.Run(name, func(t *testing.T) {
			complete := make(chan struct{}, 1)
			immich := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.ParseMultipartForm(1<<20) == nil {
					complete <- struct{}{}
				}
			}))
			defer immich.Close()
			proxy := httptest.NewServer(BackgroundUploadHandler(immich.URL))
			defer proxy.Close()

			phone, err := net.Dial("tcp", proxy.Listener.Addr().String())
			if err != nil {
				t.Fatal(err)
			}
			defer phone.Close()
			fmt.Fprintf(phone, "POST / HTTP/1.1\r\nHost: proxy\r\n%s", request)
			// Stops sending but still reads, to see how the proxy responds.
			_ = phone.(*net.TCPConn).CloseWrite()
			_ = phone.SetReadDeadline(time.Now().Add(5 * time.Second))
			response, err := http.ReadResponse(bufio.NewReader(phone), nil)
			if err != nil {
				t.Fatal(err)
			}
			// The proxy waits for Immich, so a complete upload is known by now.
			select {
			case <-complete:
				t.Fatal("Immich received a complete upload")
			default:
			}
			if response.StatusCode != http.StatusBadRequest {
				t.Fatalf("status = %d, want %d", response.StatusCode, http.StatusBadRequest)
			}
		})
	}
}

// Immich accepts an empty file, and the phone would count the photo as uploaded.
func TestBackgroundUploadRejectsEmptyFile(t *testing.T) {
	for name, upload := range map[string]struct {
		filename string
		body     io.Reader
	}{
		"image":            {"photo.jpg", strings.NewReader("")},
		"video":            {"clip.mov", strings.NewReader("")},
		"unknown length":   {"clip.mov", io.MultiReader()},
		"without filename": {"", strings.NewReader("")},
	} {
		t.Run(name, func(t *testing.T) {
			immich := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
				t.Error("Immich received an upload")
			}))
			defer immich.Close()
			req := httptest.NewRequest(http.MethodPost, "/api/assets/background", upload.body)
			req.Header.Set("X-Filename", upload.filename)
			response := httptest.NewRecorder()

			BackgroundUploadHandler(immich.URL).ServeHTTP(response, req)

			if response.Code != http.StatusBadRequest {
				t.Fatalf("status = %d, want %d", response.Code, http.StatusBadRequest)
			}
		})
	}
}

// Immich can stall at any point of its response. The upload must still end.
func TestBackgroundUploadGivesUpOnStalledImmich(t *testing.T) {
	defer func(original time.Duration) { immichResponseTimeout = original }(immichResponseTimeout)
	immichResponseTimeout = 100 * time.Millisecond

	for name, sendsHeaders := range map[string]bool{"before the headers": false, "after the headers": true} {
		t.Run(name, func(t *testing.T) {
			immich := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				_, _ = io.Copy(io.Discard, r.Body)
				if sendsHeaders {
					w.WriteHeader(http.StatusCreated)
					w.(http.Flusher).Flush()
				}
				<-r.Context().Done()
			}))
			defer immich.Close()
			defer immich.CloseClientConnections()

			req := httptest.NewRequest(http.MethodPost, "/api/assets/background", strings.NewReader("video"))
			req.Header.Set("X-Filename", "clip.mov")
			response, done := httptest.NewRecorder(), make(chan struct{})
			go func() {
				BackgroundUploadHandler(immich.URL).ServeHTTP(response, req)
				close(done)
			}()
			select {
			case <-done:
				if response.Code != http.StatusBadGateway {
					t.Fatalf("status = %d, want %d", response.Code, http.StatusBadGateway)
				}
			case <-time.After(5 * time.Second):
				t.Fatal("still waiting for Immich")
			}
		})
	}
}

func TestBackgroundUploadPreservesBytes(t *testing.T) {
	t.Setenv("PATH", "") // Without ExifTool, images must still upload unchanged.
	mp4 := "\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00mp42isom"
	for _, test := range []struct {
		name, header, start, wantName, wantType string
	}{
		{"camera RAW", "DSC01387.ARW", "II*\x00", "DSC01387.ARW", "application/octet-stream"},
		{"HEIC", "IMG_1.HEIC", "heic", "IMG_1.HEIC", "image/heic"},
		{"video", "clip.MOV", "video", "clip.MOV", "video/quicktime"},
		{"image without ExifTool", "photo.jpg", "image", "photo.jpg", "image/jpeg"},
		{"video without filename", "", mp4, "upload.mp4", "video/mp4"},
	} {
		t.Run(test.name, func(t *testing.T) {
			fake, immich := newFakeImmich(t)
			defer immich.Close()
			content := []byte(test.start + strings.Repeat("0123456789", 1000))
			req := httptest.NewRequest(http.MethodPost, "/api/assets/background", bytes.NewReader(content))
			req.Header.Set("X-File-Created-At", "2018-08-29T09:00:00+08:00")
			if test.header != "" {
				req.Header.Set("X-Filename", test.header)
			}
			BackgroundUploadHandler(immich.URL).ServeHTTP(httptest.NewRecorder(), req)
			upload := <-fake.uploads
			if upload["file"] != string(content) {
				t.Fatal("file bytes changed")
			}
			if upload["filename"] != test.wantName || upload["contentType"] != test.wantType {
				t.Fatalf("uploaded as %s (%s)", upload["filename"], upload["contentType"])
			}
			if upload["sidecar"] != "" {
				t.Fatalf("unexpected sidecar: %s", upload["sidecar"])
			}
		})
	}
}

func TestBackgroundUploadFilename(t *testing.T) {
	quickTime := "\x00\x00\x00\x14ftypqt  \x00\x00\x00\x00qt  "
	for _, test := range []struct {
		name, filename, encoding, contentType, start, wantName, wantType string
	}{
		{"encoded", "%E6%B8%AC%E8%A9%A6.MOV", "percent", "video/quicktime", quickTime, "測試.MOV", "video/quicktime"},
		{"encoded quote and line break", "a%22b%0D%0AX-Injected: 1.png", "percent", "image/png", "png", `a"bX-Injected: 1.png`, "image/png"},
		{"malformed encoding", "100%.png", "percent", "image/png", "png", "100%.png", "image/png"},
		{"percent sign from an older app", "a%20b.png", "", "image/png", "png", "a%20b.png", "image/png"},
		{"extension the proxy does not know", "DSC0001.HIF", "", "image/heif", "heif", "DSC0001.HIF", "image/heif"},
		{"video name lost", "", "", "video/quicktime", quickTime, "upload.mov", "video/quicktime"},
		{"video name cut off", "IMG_", "", "video/quicktime", quickTime, "IMG_.mov", "video/quicktime"},
		{"photo name cut off after digits", "Screenshot 2026-12-28 at 10.00.00", "", "image/png", "png", "Screenshot 2026-12-28 at 10.00.00.png", "image/png"},
		{"RAW name lost", "", "", "image/x-canon-cr3", "raw", "upload.cr3", "image/x-canon-cr3"},
		{"video declared as a photo", "", "", "image/jpeg", quickTime, "upload.mov", "video/quicktime"},
		{"video without any metadata", "", "", "", quickTime, "upload.mov", "video/quicktime"},
		{"unknown file without any metadata", "", "", "", "data", "upload.jpg", "application/octet-stream"},
	} {
		t.Run(test.name, func(t *testing.T) {
			fake, immich := newFakeImmich(t)
			defer immich.Close()
			content := test.start + strings.Repeat("0123456789", 1000)
			req := httptest.NewRequest(http.MethodPost, "/api/assets/background", strings.NewReader(content))
			for field, value := range map[string]string{
				"X-Filename": test.filename, "X-Filename-Encoding": test.encoding, "X-Content-Type": test.contentType,
			} {
				if value != "" {
					req.Header.Set(field, value)
				}
			}
			BackgroundUploadHandler(immich.URL).ServeHTTP(httptest.NewRecorder(), req)
			upload := <-fake.uploads
			if upload["filename"] != test.wantName || upload["contentType"] != test.wantType {
				t.Fatalf("uploaded as %q (%s)", upload["filename"], upload["contentType"])
			}
			if upload["file"] != content {
				t.Fatal("file bytes changed")
			}
		})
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
		read := func(part *multipart.FileHeader) string {
			file, err := part.Open()
			if err != nil {
				t.Errorf("open file part: %v", err)
				return ""
			}
			defer file.Close()
			content, _ := io.ReadAll(file)
			return string(content)
		}
		part := r.MultipartForm.File["assetData"][0]
		fields["filename"] = part.Filename
		fields["contentType"] = part.Header.Get("Content-Type")
		fields["file"] = read(part)
		if sidecars := r.MultipartForm.File["sidecarData"]; len(sidecars) > 0 {
			fields["sidecarName"] = sidecars[0].Filename
			fields["sidecar"] = read(sidecars[0])
		}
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
