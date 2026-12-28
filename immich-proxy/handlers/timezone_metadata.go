package handlers

import (
	"bytes"
	"crypto/sha1"
	"encoding/hex"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
)

var exifOffsetPattern = regexp.MustCompile(`^[+-](?:0\d|1\d|2[0-3]):[0-5]\d$`)

// storedImage is an upload kept on disk, open for reading, until remove.
type storedImage struct {
	*os.File
	dir  string
	size int64
	// SHA-1 of the received bytes, set only when ExifTool changed them.
	sourceChecksum string
}

func (i *storedImage) remove() {
	i.Close()
	os.RemoveAll(i.dir)
}

// storeWithTimezoneOffset stores an image that may lack a timezone offset, because
// ExifTool needs the complete file, and adds the offset if it is missing. For any
// other upload it returns nil without reading body.
//
// The offset is best-effort: any failure to add it (including a missing ExifTool
// install) yields the image as received. An error means the image could not be
// stored, with body already partly read.
func storeWithTimezoneOffset(body io.Reader, filename, offset, clientIP string) (_ *storedImage, err error) {
	if !exifOffsetPattern.MatchString(offset) || !canRewriteTimezone(filename) {
		return nil, nil
	}
	dir, err := os.MkdirTemp("", "immich-proxy-")
	if err != nil {
		log.Printf("[%s] Skipping image timezone normalization: %v", clientIP, err)
		return nil, nil
	}
	defer func() {
		if err != nil {
			os.RemoveAll(dir)
		}
	}()

	received := filepath.Join(dir, "received")
	checksum, err := saveFile(received, body)
	if err != nil {
		return nil, err
	}

	image := &storedImage{dir: dir}
	path, rewritten := received, filepath.Join(dir, "rewritten")
	if changed, err := addTimezoneOffsetIfMissing(received, rewritten, offset); err != nil {
		log.Printf("[%s] Skipping image timezone normalization: %v", clientIP, err)
	} else if changed {
		log.Printf("[%s] Added EXIF OffsetTimeOriginal=%s", clientIP, offset)
		path, image.sourceChecksum = rewritten, checksum
	}

	if image.File, err = os.Open(path); err != nil {
		return nil, err
	}
	info, err := image.Stat()
	if err != nil {
		image.Close()
		return nil, err
	}
	image.size = info.Size()
	return image, nil
}

// saveFile writes body to path and returns its SHA-1 in hex.
func saveFile(path string, body io.Reader) (string, error) {
	file, err := os.Create(path)
	if err != nil {
		return "", err
	}
	checksum := sha1.New()
	_, err = io.Copy(io.MultiWriter(file, checksum), body)
	if closeErr := file.Close(); err == nil {
		err = closeErr
	}
	return hex.EncodeToString(checksum.Sum(nil)), err
}

// addTimezoneOffsetIfMissing delegates lossless metadata rewriting to ExifTool.
// It writes the image with the offset to outputPath, or returns false for an
// image that already has one.
func addTimezoneOffsetIfMissing(inputPath, outputPath, offset string) (bool, error) {
	cmd := exec.Command(
		"exiftool",
		"-q", "-q",
		"-if", "not defined $OffsetTimeOriginal or $OffsetTimeOriginal eq ''",
		"-OffsetTimeOriginal="+offset,
		"-o", outputPath,
		inputPath,
	)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		if exitError, ok := err.(*exec.ExitError); ok && exitError.ExitCode() == 2 && strings.TrimSpace(stderr.String()) == "" {
			return false, nil
		}
		return false, fmt.Errorf("write OffsetTimeOriginal: %w: %s", err, strings.TrimSpace(stderr.String()))
	}
	return true, nil
}

// Restrict metadata-only rewrites to formats validated for this upload path.
// Camera RAW and HEIF (including files already containing correct GPS/EXIF)
// must always be sent to Immich without changing their bytes.
func canRewriteTimezone(filename string) bool {
	lower := strings.ToLower(filename)
	return strings.HasSuffix(lower, ".jpg") ||
		strings.HasSuffix(lower, ".jpeg") ||
		strings.HasSuffix(lower, ".png")
}
