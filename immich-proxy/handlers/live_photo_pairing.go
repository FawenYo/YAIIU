package handlers

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"sync"
	"time"
)

// A Live Photo's still and paired video arrive as independent background
// jobs, in any order and possibly hours apart. The proxy remembers the Immich
// ID of whichever half arrives first and links the pair when the second one
// does. State is in memory: a restart or another replica can miss a pair, and
// the app links any remaining pairs after its next server sync.

const (
	livePhotoRoleVideo = "video"
	livePhotoRoleStill = "still"
	livePhotoPairTTL   = 7 * 24 * time.Hour
)

type livePhotoPair struct {
	key  string
	role string
}

// livePhotoPairFromRequest scopes the client's pair key to its credentials so
// different users' identifiers can never meet, and to the asset version so
// halves from before and after an edit never pair.
func livePhotoPairFromRequest(r *http.Request) livePhotoPair {
	pairKey := r.Header.Get("X-Live-Photo-Pair-Key")
	role := r.Header.Get("X-Live-Photo-Role")
	if pairKey == "" || (role != livePhotoRoleVideo && role != livePhotoRoleStill) {
		return livePhotoPair{}
	}
	scoped := r.Header.Get("Authorization") + "\x00" + pairKey + "\x00" + r.Header.Get("X-YAIIU-Asset-Version")
	sum := sha256.Sum256([]byte(scoped))
	return livePhotoPair{key: hex.EncodeToString(sum[:]), role: role}
}

type livePhotoPairEntry struct {
	videoID string
	stillID string
	updated time.Time
}

type livePhotoPairs struct {
	mu      sync.Mutex
	entries map[string]*livePhotoPairEntry
	ttl     time.Duration
	client  *http.Client
}

func newLivePhotoPairs(ttl time.Duration) *livePhotoPairs {
	return &livePhotoPairs{
		entries: make(map[string]*livePhotoPairEntry),
		ttl:     ttl,
		client:  &http.Client{Timeout: 30 * time.Second},
	}
}

// videoID returns the paired video's Immich ID if it has already been uploaded.
func (p *livePhotoPairs) videoID(key string) string {
	if key == "" {
		return ""
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if entry := p.entries[key]; entry != nil {
		return entry.videoID
	}
	return ""
}

// complete records an uploaded half. When the other half is already known and
// the still was not linked at upload, it links them through the Immich API.
func (p *livePhotoPairs) complete(pair livePhotoPair, immichID string, linkedAtUpload bool, immichServerURL, auth, clientIP string) {
	if pair.key == "" {
		return
	}
	stillID, videoID, ok := p.record(pair, immichID, linkedAtUpload)
	if !ok {
		return
	}
	if err := p.link(immichServerURL, auth, stillID, videoID); err != nil {
		log.Printf("[%s] Failed to link Live Photo %s to video %s: %v", clientIP, stillID, videoID, err)
		return
	}
	log.Printf("[%s] Linked Live Photo %s to video %s", clientIP, stillID, videoID)
}

// record stores the half and reports the pair to link, if any. A finished
// pair is forgotten, so concurrent completions link it at most once.
func (p *livePhotoPairs) record(pair livePhotoPair, immichID string, linkedAtUpload bool) (stillID, videoID string, link bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	now := time.Now()
	for key, entry := range p.entries {
		if now.Sub(entry.updated) > p.ttl {
			delete(p.entries, key)
		}
	}
	if linkedAtUpload {
		delete(p.entries, pair.key)
		return "", "", false
	}
	entry := p.entries[pair.key]
	if entry == nil {
		entry = &livePhotoPairEntry{}
		p.entries[pair.key] = entry
	}
	if pair.role == livePhotoRoleVideo {
		entry.videoID = immichID
	} else {
		entry.stillID = immichID
	}
	entry.updated = now
	if entry.videoID == "" || entry.stillID == "" {
		return "", "", false
	}
	delete(p.entries, pair.key)
	return entry.stillID, entry.videoID, true
}

func (p *livePhotoPairs) link(immichServerURL, auth, stillID, videoID string) error {
	body, err := json.Marshal(map[string]string{"livePhotoVideoId": videoID})
	if err != nil {
		return err
	}
	req, err := http.NewRequest(http.MethodPut, fmt.Sprintf("%s/api/assets/%s", immichServerURL, stillID), bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")
	if auth != "" {
		req.Header.Set("Authorization", auth)
	}
	resp, err := p.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode < http.StatusOK || resp.StatusCode >= http.StatusMultipleChoices {
		return fmt.Errorf("immich returned %d", resp.StatusCode)
	}
	return nil
}
