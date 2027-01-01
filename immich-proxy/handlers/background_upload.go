package handlers

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"mime/multipart"
	"net/http"
	"net/textproto"
	"net/url"
	"path/filepath"
	"regexp"
	"strings"
	"sync/atomic"
	"time"
	"unicode"
)

// GetClientIP extracts the real client IP from the request.
// It checks X-Forwarded-For and X-Real-IP headers first (for proxy scenarios),
// then falls back to RemoteAddr.
func GetClientIP(r *http.Request) string {
	// Check X-Forwarded-For header first (may contain multiple IPs)
	if xff := r.Header.Get("X-Forwarded-For"); xff != "" {
		// X-Forwarded-For can contain multiple IPs: client, proxy1, proxy2...
		// The first IP is typically the original client
		ips := strings.Split(xff, ",")
		if len(ips) > 0 {
			clientIP := strings.TrimSpace(ips[0])
			if clientIP != "" {
				return clientIP
			}
		}
	}

	// Check X-Real-IP header (set by NGINX)
	if xri := r.Header.Get("X-Real-IP"); xri != "" {
		return xri
	}

	// Check CF-Connecting-IP header (Cloudflare)
	if cfIP := r.Header.Get("CF-Connecting-IP"); cfIP != "" {
		return cfIP
	}

	// Fall back to RemoteAddr
	return r.RemoteAddr
}

// BackgroundUploadRequest represents the metadata for background upload
// These are passed as URL query parameters or custom headers since
// iOS PHBackgroundResourceUploadExtension replaces httpBody with photo data
type BackgroundUploadRequest struct {
	DeviceAssetID  string `json:"deviceAssetId"`
	DeviceID       string `json:"deviceId"`
	FileCreatedAt  string `json:"fileCreatedAt"`
	FileModifiedAt string `json:"fileModifiedAt"`
	IsFavorite     string `json:"isFavorite"`
	Filename       string `json:"filename"`
	ContentType    string `json:"contentType"`
	ICloudId       string `json:"iCloudId,omitempty"`
	Latitude       string `json:"latitude,omitempty"`
	Longitude      string `json:"longitude,omitempty"`
	// PhotoKit adjustment time read before the bytes; absent when unedited.
	AdjustmentTime string `json:"adjustmentTime,omitempty"`
	// Set from the pairing store when this still's paired video already uploaded.
	LivePhotoVideoID string `json:"livePhotoVideoId,omitempty"`
	// XMP for Immich to read along with the file.
	Sidecar string `json:"-"`
}

// MobileAppMetadata represents the metadata value for mobile-app key
type MobileAppMetadata struct {
	ICloudId       string `json:"iCloudId,omitempty"`
	CreatedAt      string `json:"createdAt,omitempty"`
	AdjustmentTime string `json:"adjustmentTime,omitempty"`
	Latitude       string `json:"latitude,omitempty"`
	Longitude      string `json:"longitude,omitempty"`
}

// RemoteAssetMetadataItem represents a metadata item to send to Immich
type RemoteAssetMetadataItem struct {
	Key   string            `json:"key"`
	Value MobileAppMetadata `json:"value"`
}

// BackgroundUploadResponse represents the response from Immich server
type BackgroundUploadResponse struct {
	ID string `json:"id"`
	// Current Immich servers report "created", "replaced" or "duplicate";
	// older ones sent a boolean.
	Status    string `json:"status"`
	Duplicate bool   `json:"duplicate"`
}

const immichAssetIDHeader = "X-YAIIU-Immich-Asset-Id"

// http.DetectContentType looks at no more than this many bytes.
const sniffLength = 512

// Starts once the whole file is sent, so it does not limit the upload itself.
var immichResponseTimeout = 5 * time.Minute

// clientBody remembers a failed read from the phone, which http.Client reports
// the same way as a failure on the Immich side. Later reads fail as well: net/http
// reports a lost connection once and then a normal end of file, which would make
// a partial file look complete.
type clientBody struct {
	io.Reader
	failed atomic.Bool
}

func (b *clientBody) Read(p []byte) (int, error) {
	if b.failed.Load() {
		return 0, io.ErrUnexpectedEOF
	}
	n, err := b.Reader.Read(p)
	if err != nil && err != io.EOF {
		b.failed.Store(true)
	}
	return n, err
}

func newUploadClient() *http.Client {
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.ResponseHeaderTimeout = immichResponseTimeout
	// A streamed file cannot be sent again, so never start one on an idle
	// connection that Immich may be closing.
	transport.DisableKeepAlives = true
	return &http.Client{Transport: transport}
}

// BackgroundUploadHandler handles the background upload endpoint
// This endpoint receives raw photo/video data and streams it to Immich
// in the multipart/form-data format it expects
func BackgroundUploadHandler(immichServerURL string) http.HandlerFunc {
	pairs := newLivePhotoPairs(livePhotoPairTTL)
	client := newUploadClient()
	return func(w http.ResponseWriter, r *http.Request) {
		clientIP := GetClientIP(r)

		switch r.Method {
		case http.MethodOptions:
			// PhotoKit uses 501 to select its non-resumable upload path.
			w.WriteHeader(http.StatusNotImplemented)
			return
		case http.MethodPost:
		default:
			w.Header().Set("Allow", "OPTIONS, POST")
			http.Error(w, "Method not allowed", http.StatusMethodNotAllowed)
			return
		}

		log.Printf("[%s] Background upload request received", clientIP)

		// Extract metadata from headers (since body contains raw photo data)
		metadata := extractMetadata(r)
		log.Printf("[%s] Metadata: %+v", clientIP, metadata)

		// Files can be larger than the available memory, so they are never
		// held in it as a whole.
		body := &clientBody{Reader: r.Body}
		buffered := bufio.NewReaderSize(body, sniffLength)
		file, size := io.Reader(buffered), r.ContentLength

		// Storing or sending the file also fails when the phone disconnects.
		fail := func(message string, status int, err error) {
			if body.failed.Load() {
				message, status = "Failed to read request body", http.StatusBadRequest
			}
			log.Printf("[%s] %s: %v", clientIP, message, err)
			http.Error(w, message, status)
		}

		// iOS can send an empty file. Immich accepts it, and the phone would count
		// the photo as uploaded.
		if _, err := buffered.Peek(1); err != nil {
			fail("The file is empty", http.StatusBadRequest, err)
			return
		}

		// Immich tells photos from videos by the file extension and rejects a name
		// without one. Older app versions send names that iOS cut off at the first
		// non-ASCII character, extension included. The file content decides over the
		// headers, so a video never reaches Immich as an image.
		if !fileExtension.MatchString(metadata.Filename) || metadata.ContentType == "application/octet-stream" {
			start, _ := buffered.Peek(sniffLength) // A shorter file returns all it has.
			if detected := detectVideo(start); detected != "" {
				metadata.ContentType = detected
			}
			metadata.Filename = withExtension(metadata.Filename, metadata.ContentType)
			log.Printf("[%s] Incomplete metadata, uploading as %s (%s)", clientIP, metadata.Filename, metadata.ContentType)
		}

		image, err := storeImage(file, metadata.Filename, clientIP)
		if err != nil {
			fail("Failed to store image", http.StatusInternalServerError, err)
			return
		}
		if image != nil {
			defer image.remove()
			file, size = image.File, image.size
			// Not metadata.FileCreatedAt, which defaults to the current time.
			metadata.Sidecar, err = captureTimeSidecar(image.Name(), r.Header.Get("X-File-Created-At"))
			if err != nil {
				log.Printf("[%s] Skipping the timezone check: %v", clientIP, err)
			} else if metadata.Sidecar != "" {
				log.Printf("[%s] Adding the capture time to %s", clientIP, metadata.Filename)
			}
		}

		pair := livePhotoPairFromRequest(r)
		if pair.role == livePhotoRoleStill {
			metadata.LivePhotoVideoID = pairs.videoID(pair.key)
		}

		head, tail, contentType, err := multipartEnvelope(metadata)
		if err != nil {
			log.Printf("[%s] Failed to create multipart request: %v", clientIP, err)
			http.Error(w, "Failed to create multipart request", http.StatusInternalServerError)
			return
		}

		// Forward to Immich server. This does not use r.Context(), so that Immich
		// can finish storing a complete file after the phone disconnects.
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		immichURL := fmt.Sprintf("%s/api/assets", immichServerURL)
		req, err := http.NewRequestWithContext(ctx, http.MethodPost, immichURL,
			io.MultiReader(bytes.NewReader(head), file, bytes.NewReader(tail)))
		if err != nil {
			log.Printf("[%s] Failed to create request: %v", clientIP, err)
			http.Error(w, "Failed to create request", http.StatusInternalServerError)
			return
		}
		if size >= 0 {
			req.ContentLength = int64(len(head)) + size + int64(len(tail))
		}

		// Set headers
		req.Header.Set("Content-Type", contentType)
		req.Header.Set("Accept", "application/json")

		// Forward the Authorization header from the original request
		if auth := r.Header.Get("Authorization"); auth != "" {
			req.Header.Set("Authorization", auth)
		}

		log.Printf("[%s] Streaming %s to Immich (%d bytes)", clientIP, metadata.Filename, size)
		resp, err := client.Do(req)
		if err != nil {
			fail("Failed to forward request to Immich", http.StatusBadGateway, err)
			return
		}
		defer resp.Body.Close()
		// ResponseHeaderTimeout does not cover the rest of the response.
		defer time.AfterFunc(immichResponseTimeout, cancel).Stop()

		// Copy response from Immich back to client
		responseBody, err := io.ReadAll(resp.Body)
		if err != nil {
			log.Printf("[%s] Failed to read Immich response: %v", clientIP, err)
			http.Error(w, "Failed to read Immich response", http.StatusBadGateway)
			return
		}

		log.Printf("[%s] Immich response status: %d, body: %s", clientIP, resp.StatusCode, string(responseBody))
		if resp.StatusCode >= http.StatusOK && resp.StatusCode < http.StatusMultipleChoices {
			var uploadResponse BackgroundUploadResponse
			if err := json.Unmarshal(responseBody, &uploadResponse); err != nil {
				log.Printf("[%s] Failed to parse Immich upload response: %v", clientIP, err)
			} else if uploadResponse.ID != "" {
				w.Header().Set(immichAssetIDHeader, uploadResponse.ID)
				// Immich ignores livePhotoVideoId on a duplicate still.
				duplicate := uploadResponse.Duplicate || uploadResponse.Status == "duplicate"
				linkedAtUpload := metadata.LivePhotoVideoID != "" && !duplicate
				defer pairs.complete(pair, uploadResponse.ID, linkedAtUpload, immichServerURL, r.Header.Get("Authorization"), clientIP)
			}
		}

		// Copy response headers
		for key, values := range resp.Header {
			for _, value := range values {
				w.Header().Add(key, value)
			}
		}

		w.WriteHeader(resp.StatusCode)
		w.Write(responseBody)
	}
}

// fileExtension requires a letter, because a name that iOS cut off can end in
// digits: "Screenshot 2026-12-28 at 10.00.00".
var fileExtension = regexp.MustCompile(`\.[0-9]?[A-Za-z][A-Za-z0-9]{1,4}$`)

// extensions holds the types the app sends, each with an extension Immich accepts.
var extensions = map[string]string{
	"image/avif":            ".avif",
	"image/dng":             ".dng",
	"image/gif":             ".gif",
	"image/heic":            ".heic",
	"image/heif":            ".heif",
	"image/jpeg":            ".jpg",
	"image/jxl":             ".jxl",
	"image/png":             ".png",
	"image/tiff":            ".tiff",
	"image/webp":            ".webp",
	"image/x-adobe-dng":     ".dng",
	"image/x-canon-cr2":     ".cr2",
	"image/x-canon-cr3":     ".cr3",
	"image/x-fuji-raf":      ".raf",
	"image/x-nikon-nef":     ".nef",
	"image/x-nikon-nrw":     ".nrw",
	"image/x-olympus-orf":   ".orf",
	"image/x-panasonic-rw2": ".rw2",
	"image/x-sony-arw":      ".arw",
	"video/3gpp":            ".3gp",
	"video/avi":             ".avi",
	"video/mp4":             ".mp4",
	"video/quicktime":       ".mov",
	"video/webm":            ".webm",
	"video/x-m4v":           ".m4v",
}

func withExtension(filename, contentType string) string {
	if fileExtension.MatchString(filename) {
		return filename
	}
	if extension, ok := extensions[contentType]; ok {
		return filename + extension
	}
	return filename + ".jpg"
}

// detectVideo returns the type of a video from its first bytes, or "" for other files.
func detectVideo(start []byte) string {
	// http.DetectContentType does not know QuickTime, the format iPhones record in.
	if len(start) >= 12 && string(start[4:12]) == "ftypqt  " {
		return "video/quicktime"
	}
	if detected := http.DetectContentType(start); strings.HasPrefix(detected, "video/") {
		return detected
	}
	return ""
}

// filenameFromHeader decodes names the app sends percent-encoded. Decoding can
// yield control characters, which a header value cannot otherwise contain.
func filenameFromHeader(r *http.Request) string {
	filename := r.Header.Get("X-Filename")
	if r.Header.Get("X-Filename-Encoding") != "percent" {
		return filename
	}
	decoded, err := url.PathUnescape(filename)
	if err != nil {
		return filename
	}
	return strings.Map(func(char rune) rune {
		if unicode.IsControl(char) {
			return -1
		}
		return char
	}, decoded)
}

// extractMetadata extracts upload metadata from request headers
func extractMetadata(r *http.Request) BackgroundUploadRequest {
	// Try to get metadata from custom headers first
	metadata := BackgroundUploadRequest{
		DeviceAssetID:  r.Header.Get("X-Device-Asset-Id"),
		DeviceID:       r.Header.Get("X-Device-Id"),
		FileCreatedAt:  r.Header.Get("X-File-Created-At"),
		FileModifiedAt: r.Header.Get("X-File-Modified-At"),
		IsFavorite:     r.Header.Get("X-Is-Favorite"),
		Filename:       filenameFromHeader(r),
		ContentType:    r.Header.Get("X-Content-Type"),
		ICloudId:       r.Header.Get("X-iCloud-Id"),
		Latitude:       r.Header.Get("X-Latitude"),
		Longitude:      r.Header.Get("X-Longitude"),
		AdjustmentTime: r.Header.Get("X-Adjustment-Time"),
	}

	// Fall back to query parameters if headers are not set
	query := r.URL.Query()
	if metadata.DeviceAssetID == "" {
		metadata.DeviceAssetID = query.Get("deviceAssetId")
	}
	if metadata.DeviceID == "" {
		metadata.DeviceID = query.Get("deviceId")
	}
	if metadata.FileCreatedAt == "" {
		metadata.FileCreatedAt = query.Get("fileCreatedAt")
	}
	if metadata.FileModifiedAt == "" {
		metadata.FileModifiedAt = query.Get("fileModifiedAt")
	}
	if metadata.IsFavorite == "" {
		metadata.IsFavorite = query.Get("isFavorite")
	}
	if metadata.Filename == "" {
		metadata.Filename = query.Get("filename")
	}
	if metadata.ContentType == "" {
		metadata.ContentType = query.Get("contentType")
	}
	if metadata.ICloudId == "" {
		metadata.ICloudId = query.Get("iCloudId")
	}
	if metadata.Latitude == "" {
		metadata.Latitude = query.Get("latitude")
	}
	if metadata.Longitude == "" {
		metadata.Longitude = query.Get("longitude")
	}

	// Set defaults
	if metadata.DeviceID == "" {
		metadata.DeviceID = "ios-immich-uploader"
	}
	if metadata.IsFavorite == "" {
		metadata.IsFavorite = "false"
	}
	if metadata.Filename == "" {
		metadata.Filename = "upload"
	}
	if metadata.ContentType == "" {
		metadata.ContentType = guessContentType(metadata.Filename)
	}

	// Generate device asset ID if not provided
	if metadata.DeviceAssetID == "" {
		metadata.DeviceAssetID = fmt.Sprintf("%s-%d", metadata.Filename, time.Now().UnixNano())
	}

	// Set timestamps if not provided
	now := time.Now().UTC().Format(time.RFC3339)
	if metadata.FileCreatedAt == "" {
		metadata.FileCreatedAt = now
	}
	if metadata.FileModifiedAt == "" {
		metadata.FileModifiedAt = now
	}

	return metadata
}

// multipartEnvelope returns the bytes that go before and after the file in the
// multipart/form-data body for Immich, so that the file itself can be streamed.
func multipartEnvelope(metadata BackgroundUploadRequest) (head, tail []byte, contentType string, err error) {
	envelope := &bytes.Buffer{}
	writer := multipart.NewWriter(envelope)

	// Add form fields
	fields := map[string]string{
		"deviceAssetId":  metadata.DeviceAssetID,
		"deviceId":       metadata.DeviceID,
		"fileCreatedAt":  metadata.FileCreatedAt,
		"fileModifiedAt": metadata.FileModifiedAt,
		"isFavorite":     metadata.IsFavorite,
	}
	if metadata.LivePhotoVideoID != "" {
		fields["livePhotoVideoId"] = metadata.LivePhotoVideoID
	}

	for key, value := range fields {
		if err := writer.WriteField(key, value); err != nil {
			return nil, nil, "", fmt.Errorf("failed to write field %s: %w", key, err)
		}
	}

	// Include reconciliation metadata when the upload supplies it.
	if metadata.ICloudId != "" {
		metadataItem := RemoteAssetMetadataItem{
			Key: "mobile-app",
			Value: MobileAppMetadata{
				ICloudId:       metadata.ICloudId,
				CreatedAt:      metadata.FileCreatedAt,
				Latitude:       metadata.Latitude,
				Longitude:      metadata.Longitude,
				AdjustmentTime: metadata.AdjustmentTime,
			},
		}
		metadataJSON, err := json.Marshal([]RemoteAssetMetadataItem{metadataItem})
		if err != nil {
			return nil, nil, "", fmt.Errorf("failed to marshal metadata: %w", err)
		}
		if err := writer.WriteField("metadata", string(metadataJSON)); err != nil {
			return nil, nil, "", fmt.Errorf("failed to write metadata field: %w", err)
		}
	}

	createFile := func(field, filename, contentType string) (io.Writer, error) {
		h := make(textproto.MIMEHeader)
		h.Set("Content-Disposition", multipart.FileContentDisposition(field, filename))
		h.Set("Content-Type", contentType)
		return writer.CreatePart(h)
	}
	if metadata.Sidecar != "" {
		sidecar, err := createFile("sidecarData", metadata.Filename+".xmp", "application/xml")
		if err != nil {
			return nil, nil, "", fmt.Errorf("failed to create sidecar: %w", err)
		}
		if _, err := io.WriteString(sidecar, metadata.Sidecar); err != nil {
			return nil, nil, "", fmt.Errorf("failed to write sidecar: %w", err)
		}
	}
	if _, err := createFile("assetData", metadata.Filename, metadata.ContentType); err != nil {
		return nil, nil, "", fmt.Errorf("failed to create form file: %w", err)
	}
	headLength := envelope.Len()

	if err := writer.Close(); err != nil {
		return nil, nil, "", fmt.Errorf("failed to close multipart writer: %w", err)
	}

	content := envelope.Bytes()
	return content[:headLength], content[headLength:], writer.FormDataContentType(), nil
}

// guessContentType guesses the content type based on file extension
func guessContentType(filename string) string {
	ext := strings.ToLower(filepath.Ext(filename))
	switch ext {
	case ".jpg", ".jpeg":
		return "image/jpeg"
	case ".png":
		return "image/png"
	case ".gif":
		return "image/gif"
	case ".heic", ".heif":
		return "image/heic"
	case ".dng":
		return "image/dng"
	case ".raw":
		return "image/raw"
	case ".mp4":
		return "video/mp4"
	case ".mov":
		return "video/quicktime"
	case ".avi":
		return "video/avi"
	case ".webp":
		return "image/webp"
	default:
		return "application/octet-stream"
	}
}

// HealthHandler returns a simple health check endpoint
func HealthHandler(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{
		"status": "ok",
		"time":   time.Now().UTC().Format(time.RFC3339),
	})
}
