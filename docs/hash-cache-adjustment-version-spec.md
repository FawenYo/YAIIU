# Hash Cache Adjustment Version

## Purpose

`hash_cache` stores the SHA-1 of each asset's media, so an asset is not read and hashed again
on every launch. A cached hash can only be reused while the media is unchanged. PhotoKit makes
this hard: `fetchPersistentChanges(since:)` and `PHAsset.modificationDate` report many changes
that do not touch media bytes, such as opening a photo in Apple Photos, favorites, album
membership, iCloud state, and Photos analysis. If any of those invalidated the cache, a large
library would be rehashed (and iCloud originals downloaded) all the time.

The cache is therefore keyed on an **adjustment version**. This is the same signal the official
Immich iOS app uses (`local_asset_entity.adjustment_time`, compared in
`mobile/lib/infrastructure/repositories/local_album.repository.dart` `_upsertAssetsDarwin`).
Because both apps use the same signal, checksums imported from the Immich database keep a
version that can be compared directly.

## Value format

Built by `PhotoAssetAdjustmentVersion` in `YAIIU/Shared/BackgroundUploadDatabase.swift`.
Both the app and the extension use it.

| Value | Meaning |
|---|---|
| `adj:none` | PhotoKit `adjustmentTimestamp` is nil (asset never edited) |
| `adj:<Int64 seconds>` | `Int64(adjustmentTimestamp.timeIntervalSince1970)`, truncated toward zero exactly as in Immich `PHAssetExtensions.swift` |
| `mod:<Double>` / `mod:none` | Fallback when `PHAsset` stops responding to the private `adjustmentTimestamp` selector |
| SQL `NULL` | Unknown: a legacy (v0.1.9 and earlier) row, or an import from an Immich DB without `adjustment_time` |

API:
- `make(for: PHAsset) -> String` reads the private KVC key `adjustmentTimestamp`, but only after `responds(to:)` succeeds, so a missing key cannot raise `NSUnknownKeyException`.
- `make(adjustmentTimestamp: Date?) -> String`
- `make(modificationDateFallback: Date?) -> String`
- `make(immichAdjustmentTime: String?) -> String?` parses drift ISO-8601 text such as `2024-05-01T12:34:56.000Z` or `...+08:00`. It drops fractional seconds before parsing. `nil` input maps to `adj:none`. Unparseable text returns `nil` (unknown).

## Storage

- `hash_cache.asset_adjustment_version TEXT` (schema v10)
- `uploaded_assets.asset_adjustment_version TEXT` (schema v11). Upload receipts carry the version of the asset that was uploaded.
- The foreground reconciliation temp table `foreground_snapshot.adjustment_version`

v10 and v11 were rewritten in place before release. v0.1.9 shipped schema v8, so a released
database upgrades directly to the final columns. A development database already at
`user_version >= 10` with the old `asset_resource_fingerprint` columns must be reset
(reinstall the app).

## Where it is compared

All comparisons are plain string equality, and `NULL` always means unknown:
- Background extension: `BackgroundUploadDatabase.commitPersistentChange` (`updatedAssetAdjustmentVersions`).
- Foreground journal and snapshot: `HashCacheRepository.applyForegroundPhotoChanges`, `resetCacheForModifiedAssets`, `reconcileForegroundPendingAssets`.
- After hashing: `HashManager` discards the result when the version captured in `AssetResourcePlan.adjustmentVersion` no longer matches the current asset.
- Live PhotoKit notifications: `PhotoLibraryManager.photoLibraryDidChange` uses `PhotoKitInventoryChangePolicy` (`YAIIU/Services/PhotoLibraryIndexGeneration.swift`). An incremental notification with no inserts, removals or moves, at most `maxInspectedChanges` (500) changed assets, and every changed asset's current version equal to its stored non-NULL version (`HashCacheRepository.storedAdjustmentVersions(for:)`) does not bump `inventoryChangeRevision`. iCloud thumbnail downloads and other metadata updates therefore do not start a foreground reconciliation or mark the inventory stale. Thumbnails and the grid fetch still refresh. A missing or NULL stored version, a different version, or a lookup that does not finish within 50ms (the database is busy) bumps the revision as before. The persistent-change token is not advanced, so the next reconciliation replays these changes and finds them unchanged.
- Baseline: `HashCacheRepository.backfillPhotoKitVersionMetadata`. A row with a stored version that differs from the current one is invalidated. A row with no evidence at all is stamped with the current version.
- First checkpoint: `HashCacheRepository.commitInitialForegroundPhotoBootstrap` queues for per-asset PhotoKit verification only the rows that have both a version and a modification date. Rows without a date (fresh Immich imports, legacy rows) are left to the batched baseline above. Queuing a whole imported library for per-asset verification is far slower and is what made a large import hang on "Preparing".

The UI reports the two first-run passes separately through `PhotoKitBaselineProgress.stage`: `.inventory` while the PhotoKit identifiers are being read, and `.hashVersions` while the baseline runs.

## Immich SQLite import

`ImmichSQLiteImporter.readLocalHashes(db:remoteChecksums:)` reads `id`, `checksum` and, when
`PRAGMA table_info(local_asset_entity)` lists it, `adjustment_time`.
`HashCacheRepository.batchSaveHashCache` stores the imported version with a NULL
modification date and never overwrites an existing row. After the import,
`PhotoLibraryManager.backfillUnknownHashVersionsAfterImport()` runs the baseline:

- Imported version equals current: the hash is kept and the modification date is stamped. No rehash.
- Imported version differs (the asset was edited after Immich last synced): the hash is deleted, the asset is queued in `foreground_photo_pending_assets`, and it is rehashed.
- The Immich DB has no `adjustment_time` column, or the value cannot be parsed: the version is `NULL` and the legacy "stamp without evidence" baseline applies.

This works because Immich clears `checksum` whenever `adjustment_time` changes. A non-NULL
Immich checksum therefore always belongs to the `adjustment_time` on the same row.

## Server metadata (reuse after reinstall)

Uploads and metadata updates write the official app's `mobile-app` tuple: `iCloudId`, `createdAt`,
`adjustmentTime` (whole seconds, omitted when unedited), `latitude`, `longitude`. Metadata updates
also keep YAIIU's `sourceChecksum`, the original checksum of photos that earlier versions changed
during upload. Background uploads send `X-Adjustment-Time` and immich-proxy writes it. An
edited asset's background upload also sends its original resource; that resource omits
`X-Adjustment-Time`, because its bytes are the unedited version's primary bytes, not the edit's.

- Reading: the sync parser derives `server_assets_cache.adjustment_version` with
  `make(immichAdjustmentTime:)`, only when `createdAt` is present. Without `createdAt`, a missing
  `adjustmentTime` means unknown, not unedited.
- Writing on update: a metadata PUT replaces the whole value, so the tuple is written only when a
  local hash equal to the server bytes proves an `adj:` version (`ServerMetadataState`,
  `CloudMetadataCandidate.needsAdjustmentTimePublish`). Receipt matches do not prove anything,
  because the asset may have been edited after upload. Earlier uploads are backfilled once through
  the iCloud ID sync (`adjustmentTimeBackfillCompleted`), after the first server sync.
- Reuse: `HashManager.tryICloudIdMatching` saves a server checksum without hashing when the asset
  has no cached hash, its iCloud asset and current version equal a server asset owned by the user,
  the media type matches, and exactly one checksum qualifies. A JPEG+RAW pair needs both halves,
  told apart by the RAW's filename; the primary's name is ignored, because an edit's render has been
  uploaded under several names (`ICloudChecksumReuse`).
- iCloud ID prefix: `iCloudId` is `<device-local ID>:<n>:<iCloud GUID>`, so devices sharing a library
  state the same asset with different prefixes. Lookups use the GUID only. A metadata update keeps
  the server's ID when its GUID already matches (`publishedICloudId`), so two devices on one Immich
  account do not keep replacing each other's value. When they uploaded different bytes for one
  version, the checksum stated under the device's own ID is reused.
- Background uploads: after a login, the extension creates no jobs until the app has finished this
  match once (`InitialServerMatch`), because it cannot tell which photos the server already has. It
  waits at most 24 hours, since the match needs the app in the foreground. Queued jobs are cancelled
  when the app finds the whole asset on the server and this device uploaded no part of it.
- Live Photos: the hash covers only the still, so a match does not prove that the server has the
  video. The asset stream states it (`livePhotoVideoId`). After a sync or a match,
  `LivePhotoLinkService.queueMissingVideos` marks Live Photos whose server still has no video
  (`hash_cache.live_video_missing`), which shows them as not uploaded, and queues them behind newer
  photos. The extension then uploads only the video, and the next sync links it. A cache from before
  schema version 20 lacks this field, so the first sync after the upgrade receives every asset once
  more without clearing the cache (`forgetAssetCheckpoint`).
- Limit: uploads made before this tuple existed state `createdAt` without `adjustmentTime`. If such
  an asset was edited before upload and later reverted, it matches the edited server bytes. The
  official app accepts the same case.

## Known limits

- A media byte replacement without an adjustment is not detected. Immich accepts the same limit.
- Two edits within the same second share a version, because only whole seconds are stored.
- `adjustmentTimestamp` is private API. If it disappears, the `mod:` fallback avoids stalling, at the cost of the metadata-update rehash storms described above.

## Extending safely

- Changing the value format invalidates every stored version once. A one-time full rehash is the cost; it does not cause incorrect results.
- Keep `make(immichAdjustmentTime:)` consistent with `make(adjustmentTimestamp:)`. `BackgroundUploadPolicyTests.testImmichAdjustmentTimeMapsToPhotoKitAdjustmentVersion` guards this.
- Never treat `NULL` as equal to a known version. Unknown rows go through the baseline path only.
