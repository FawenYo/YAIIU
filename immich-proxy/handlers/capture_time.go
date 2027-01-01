package handlers

import (
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"strings"
	"time"
)

// storedImage is an upload kept on disk, open for reading, until remove.
type storedImage struct {
	*os.File
	size int64
}

func (i *storedImage) remove() {
	i.Close()
	os.Remove(i.Name())
}

// storeImage stores an image that may lack a timezone, because ExifTool needs the
// complete file. For any other upload it returns nil without reading body. An error
// means the image could not be stored, with body already partly read.
func storeImage(body io.Reader, filename, clientIP string) (*storedImage, error) {
	if !mayLackTimezone(filename) {
		return nil, nil
	}
	file, err := os.CreateTemp("", "immich-proxy-")
	if err != nil {
		log.Printf("[%s] Skipping the timezone check: %v", clientIP, err)
		return nil, nil
	}
	image := &storedImage{File: file}
	if image.size, err = io.Copy(file, body); err == nil {
		_, err = file.Seek(0, io.SeekStart)
	}
	if err != nil {
		image.remove()
		return nil, err
	}
	return image, nil
}

// Other formats, such as camera RAW, HEIF and video, normally state their timezone.
func mayLackTimezone(filename string) bool {
	lower := strings.ToLower(filename)
	return strings.HasSuffix(lower, ".jpg") ||
		strings.HasSuffix(lower, ".jpeg") ||
		strings.HasSuffix(lower, ".png")
}

// captureTimeSidecar returns an XMP sidecar with the capture time of an image that
// does not state its timezone, or "" when Immich needs none. Without it, Immich
// takes the local time in the image for UTC. The image itself has to stay as it is,
// because Immich recognizes a duplicate only by the checksum of the file.
//
// createdAt is the creation date in the photo library, so its distance to the local
// time in the image is the timezone offset. An image without a capture time gets
// createdAt, which carries the timezone of the phone.
func captureTimeSidecar(path, createdAt string) (string, error) {
	created, err := time.Parse(time.RFC3339, createdAt)
	if err != nil {
		return "", err
	}
	output, err := exec.Command("exiftool", "-T", "-n",
		"-OffsetTimeOriginal", "-OffsetTimeDigitized", "-GPSLatitude", "-GPSLongitude",
		"-SubSecDateTimeOriginal", "-DateTimeOriginal", "-SubSecCreateDate", "-CreateDate",
		path).Output()
	if err != nil {
		return "", fmt.Errorf("read image metadata: %w", err)
	}
	tags := strings.Split(strings.TrimSpace(string(output)), "\t")
	if len(tags) != 8 {
		return "", fmt.Errorf("read image metadata: unexpected output %q", output)
	}
	// Immich finds the timezone of a location by itself. Some cameras write 0, 0
	// when they have none.
	hasOffset := tags[0] != "-" || tags[1] != "-"
	hasLocation := tags[2] != "-" && tags[3] != "-" && (tags[2] != "0" || tags[3] != "0")
	dates := tags[4:]
	for _, date := range dates {
		// Dates in XMP can carry an offset of their own.
		if _, err := time.Parse("2006:01:02 15:04:05Z07:00", date); err == nil {
			hasOffset = true
		}
	}
	if hasOffset || hasLocation {
		return "", nil
	}

	captured := created
	for _, date := range dates {
		local, err := time.Parse("2006:01:02 15:04:05", date)
		if err != nil {
			continue
		}
		offset, ok := captureOffset(local, created)
		if !ok {
			return "", nil
		}
		captured = local.Add(-offset).In(time.FixedZone("", int(offset.Seconds())))
		break
	}
	return `<x:xmpmeta xmlns:x="adobe:ns:meta/">` +
		`<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">` +
		`<rdf:Description rdf:about="" xmlns:exif="http://ns.adobe.com/exif/1.0/"` +
		` exif:DateTimeOriginal="` + captured.Format("2006-01-02T15:04:05.999999-07:00") + `"/>` +
		`</rdf:RDF></x:xmpmeta>`, nil
}

// captureOffset returns the timezone offset of local, a local time parsed as UTC,
// taken at created. It reports false when the two do not describe the same moment,
// for example because the date was changed in Photos. Offsets are multiples of 15
// minutes; some apps save a photo moments after taking it.
func captureOffset(local, created time.Time) (time.Duration, bool) {
	distance := local.Sub(created)
	offset := distance.Round(15 * time.Minute)
	return offset, (distance-offset).Abs() <= time.Minute && offset >= -12*time.Hour && offset <= 14*time.Hour
}
