import SQLite3
import XCTest
@testable import YAIIU

final class ServerAssetRepositoryTests: XCTestCase {
    private var databaseURL: URL!
    private var connection: SQLiteConnection!
    private var repository: ServerAssetRepository!
    private var uploadRepository: UploadRecordRepository!
    private var hashRepository: HashCacheRepository!
    override func setUp() {
        super.setUp()
        databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("yaiiu-tests-\(UUID().uuidString).sqlite")
        connection = SQLiteConnection.testing(databasePath: databaseURL.path)
        connection.ensureInitialized()
        repository = ServerAssetRepository(connection: connection)
        uploadRepository = UploadRecordRepository(connection: connection)
        hashRepository = HashCacheRepository(connection: connection)
    }

    override func tearDown() {
        hashRepository = nil
        uploadRepository = nil
        repository = nil
        connection = nil
        for suffix in ["", "-shm", "-wal"] {
            try? FileManager.default.removeItem(atPath: databaseURL.path + suffix)
        }
        databaseURL = nil
        super.tearDown()
    }

    func testMetadataForMissingRowIsStagedAndMergedOnSave() {
        let source = "0123456789abcdef0123456789abcdef01234567"
        XCTAssertTrue(repository.updateICloudIds(["asset-1": "cloud-1"]))
        XCTAssertTrue(repository.updateSourceChecksums(["asset-1": source]))
        XCTAssertNil(repository.getServerAssetByImmichId("asset-1"))
        XCTAssertEqual(repository.pendingSourceChecksums(for: ["asset-1", "other"]), [source])

        XCTAssertTrue(repository.saveServerAssets([ServerAssetRecord(immichId: "asset-1", checksum: "server")]))

        let saved = repository.getServerAssetByImmichId("asset-1")
        XCTAssertEqual(saved?.iCloudId, "cloud-1")
        XCTAssertEqual(saved?.sourceChecksum, source)
        XCTAssertTrue(repository.pendingSourceChecksums(for: ["asset-1"]).isEmpty)
    }

    func testMetadataForCachedRowIsNotStaged() {
        XCTAssertTrue(repository.saveServerAssets([ServerAssetRecord(immichId: "asset-1", checksum: "server")]))
        XCTAssertTrue(repository.updateSourceChecksums(["asset-1": "source"]))

        XCTAssertEqual(repository.getServerAssetByImmichId("asset-1")?.sourceChecksum, "source")
        XCTAssertTrue(repository.pendingSourceChecksums(for: ["asset-1"]).isEmpty)
    }

    func testClearingStagedICloudIdKeepsItOffTheMergedRow() {
        XCTAssertTrue(repository.updateICloudIds(["asset-1": "cloud-1"]))
        XCTAssertTrue(repository.clearICloudIds(for: ["asset-1"]))

        XCTAssertTrue(repository.saveServerAssets([ServerAssetRecord(immichId: "asset-1", checksum: "server")]))

        XCTAssertNil(repository.getServerAssetByImmichId("asset-1")?.iCloudId)
    }

    func testTrashRetainsMetadataForRestoreAndPermanentDeleteDropsIt() {
        XCTAssertTrue(repository.saveServerAssets([
            ServerAssetRecord(immichId: "trashed", checksum: "a", sourceChecksum: "source-a", iCloudId: "cloud-a"),
            ServerAssetRecord(immichId: "purged", checksum: "b", sourceChecksum: "source-b"),
        ]))

        XCTAssertTrue(repository.deleteServerAssets(["trashed"], retainingMetadata: true))
        XCTAssertTrue(repository.deleteServerAssets(["purged"], retainingMetadata: true))
        XCTAssertTrue(repository.deleteServerAssets(["purged"], retainingMetadata: false))
        XCTAssertEqual(repository.pendingSourceChecksums(for: ["trashed", "purged"]), ["source-a"])

        XCTAssertTrue(repository.saveServerAssets([ServerAssetRecord(immichId: "trashed", checksum: "a")]))

        let restored = repository.getServerAssetByImmichId("trashed")
        XCTAssertEqual(restored?.iCloudId, "cloud-a")
        XCTAssertEqual(restored?.sourceChecksum, "source-a")
    }

    func testClearingServerCacheDropsStagedMetadata() {
        XCTAssertTrue(repository.updateSourceChecksums(["asset-1": "source"]))

        XCTAssertTrue(repository.clearServerAssetsCache())

        XCTAssertTrue(repository.pendingSourceChecksums(for: ["asset-1"]).isEmpty)
    }

    func testPhotoAssetSnapshotDiagnosticSummaryIncludesStableMetadata() {
        let snapshot = PhotoAssetSnapshot(
            localIdentifier: "asset-1",
            modificationDate: Date(timeIntervalSince1970: 200),
            isHidden: false,
            creationDate: Date(timeIntervalSince1970: 100),
            isFavorite: true,
            hasAdjustments: false,
            adjustmentFormatIdentifier: nil,
            resources: [
                PhotoAssetResourceSnapshot(
                    typeDescription: "fullSizePhoto",
                    uniformTypeIdentifier: "public.jpeg",
                    originalFilename: "photo.jpg",
                    fileSize: 1234
                )
            ]
        )

        let summary = snapshot.diagnosticSummary(
            storedModificationDate: Date(timeIntervalSince1970: 100)
        )

        XCTAssertTrue(summary.contains("asset=asset-1"))
        XCTAssertTrue(summary.contains("storedModificationDate=100.0"))
        XCTAssertTrue(summary.contains("currentModificationDate=200.0"))
        XCTAssertTrue(summary.contains("creationDate=100.0"))
        XCTAssertTrue(summary.contains("favorite=true"))
        XCTAssertTrue(summary.contains("hasAdjustments=false"))
        XCTAssertTrue(summary.contains("public.jpeg/photo.jpg/1234"))
    }

    func testUploadReceiptQueriesMatchIdentifierAndResourceType() {
        execute("""
            INSERT INTO uploaded_assets
              (asset_id, resource_type, filename, immich_id, uploaded_at)
            VALUES ('receipt-identifier-with-a-long-lived-value/L0/001', 'jpeg',
                    'image.jpg', 'remote-receipt', 100);
            """)
        let identifier = "receipt-identifier-with-a-long-lived-value/L0/001"

        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: identifier))
        XCTAssertTrue(uploadRepository.isAssetUploaded(localIdentifier: identifier, resourceType: "jpeg"))
        XCTAssertFalse(uploadRepository.isAssetUploaded(localIdentifier: identifier, resourceType: "raw"))
        XCTAssertFalse(uploadRepository.isAnyResourceUploaded(localIdentifier: "missing-receipt"))
        XCTAssertEqual(uploadRepository.getUploadRecords(for: identifier).map(\.filename), ["image.jpg"])
    }

    func testDeletingUploadReceiptRemovesOnlyMatchingIdentifier() {
        execute("""
            INSERT INTO uploaded_assets
              (asset_id, resource_type, filename, immich_id, uploaded_at)
            VALUES ('receipt-to-delete-with-a-long-identifier/L0/001', 'jpeg', 'image.jpg', 'remote', 100),
                   ('keep-this-receipt', 'jpeg', 'other.jpg', 'other-remote', 100);
            """)

        uploadRepository.deleteUploadRecord(for: "receipt-to-delete-with-a-long-identifier/L0/001")

        XCTAssertEqual(sqlCount("SELECT COUNT(*) FROM uploaded_assets;"), 1)
        XCTAssertEqual(sqlCount("SELECT COUNT(*) FROM uploaded_assets WHERE asset_id = 'keep-this-receipt';"), 1)
    }

    func testAssetUpsertWithoutICloudIdPreservesExistingValue() {
        XCTAssertTrue(repository.saveServerAssets([record(checksum: "old", iCloudId: "cloud-1")]))

        XCTAssertTrue(repository.saveServerAssets([record(checksum: "new", iCloudId: nil)], syncType: "delta"))

        XCTAssertEqual(repository.getServerAssetByChecksum("new")?.iCloudId, "cloud-1")
    }

    func testAssetUpsertWithICloudIdReplacesExistingValue() {
        XCTAssertTrue(repository.saveServerAssets([record(checksum: "old", iCloudId: "cloud-1")]))

        XCTAssertTrue(repository.saveServerAssets([record(checksum: "new", iCloudId: "cloud-2")], syncType: "delta"))

        XCTAssertEqual(repository.getServerAssetByChecksum("new")?.iCloudId, "cloud-2")
    }
    func testAssetDeltaPreservesSourceChecksumWhileUpdatingServerChecksum() {
        XCTAssertTrue(repository.saveServerAssets([
            record(checksum: "server-old", sourceChecksum: "original", iCloudId: "cloud-1")
        ]))

        XCTAssertTrue(repository.saveServerAssets([
            record(checksum: "server-new", sourceChecksum: nil, iCloudId: nil)
        ], syncType: "delta"))

        let asset = repository.getServerAssetByImmichId("asset-1")
        XCTAssertEqual(asset?.checksum, "server-new")
        XCTAssertEqual(asset?.sourceChecksum, "original")
        XCTAssertEqual(repository.getServerAssetByChecksum("original")?.immichId, "asset-1")
    }

    func testSourceChecksumLookupSkipsMissingRowsAndNullChecksums() {
        XCTAssertTrue(repository.saveServerAssets([
            record(checksum: "sum-a", sourceChecksum: "original-a", iCloudId: nil),
            ServerAssetRecord(immichId: "asset-null", checksum: "sum-n", sourceChecksum: nil, originalFilename: nil, assetType: "IMAGE", updatedAt: nil, iCloudId: nil, ownerId: "owner-1")
        ]))

        let found = repository.sourceChecksums(for: ["asset-1", "asset-null", "asset-missing"])

        XCTAssertEqual(found, ["asset-1": "original-a"])
    }


    func testMetadataOnlyUpsertUpdatesExistingAsset() {
        XCTAssertTrue(repository.saveServerAssets([record(checksum: "sum", iCloudId: nil)]))

        XCTAssertTrue(repository.updateICloudIds(["asset-1": "cloud-1"]))

        XCTAssertEqual(repository.getServerAssetByChecksum("sum")?.iCloudId, "cloud-1")
    }

    func testMetadataDeleteClearsExistingICloudId() {
        XCTAssertTrue(repository.saveServerAssets([record(checksum: "sum", iCloudId: "cloud-1")]))

        XCTAssertTrue(repository.clearICloudIds(for: ["asset-1"]))

        XCTAssertNil(repository.getServerAssetByChecksum("sum")?.iCloudId)
    }

    func testMetadataUpdateDoesNotCreateIncompleteAsset() {
        XCTAssertTrue(repository.updateICloudIds(["missing": "cloud-1"]))

        XCTAssertEqual(repository.getServerAssetsCacheCount(), 0)
    }

    func testAssetSaveReturnsFalseWhenCommitFails() {
        installDeferredCommitFailure(triggerEvent: "INSERT")

        XCTAssertFalse(repository.saveServerAssets([record(checksum: "sum", iCloudId: "cloud-1")]))
    }

    func testAlbumAssetIdsSelectsOnlyPrimaryResourceForOwnedAsset() {
        let assetId = "asset-primary"
        let immichId = "11111111-1111-4111-8111-111111111111"
        XCTAssertTrue(repository.saveServerAssets([
            ServerAssetRecord(
                immichId: immichId,
                checksum: "sum-primary",
                originalFilename: "photo.jpg",
                assetType: "IMAGE",
                updatedAt: "2026-08-25T00:00:00Z",
                iCloudId: nil,
                ownerId: "owner-1"
            )
        ]))
        uploadRepository.recordUploadedAsset(localIdentifier: assetId, resourceType: "jpeg", filename: "photo.jpg", immichId: immichId)
        uploadRepository.recordUploadedAsset(localIdentifier: assetId, resourceType: "raw", filename: "photo.dng", immichId: "22222222-2222-4222-8222-222222222222")

        XCTAssertEqual(try uploadRepository.albumAssetIds(for: [assetId], ownerId: "owner-1"), [immichId])
    }

    func testAlbumAssetIdsRejectsForeignOwnerAndVideoResource() {
        let assetId = "asset-video"
        let foreignId = "33333333-3333-4333-8333-333333333333"
        XCTAssertTrue(repository.saveServerAssets([
            ServerAssetRecord(
                immichId: foreignId,
                checksum: "sum-foreign",
                originalFilename: "clip.mov",
                assetType: "VIDEO",
                updatedAt: "2026-08-25T00:00:00Z",
                iCloudId: nil,
                ownerId: "owner-2"
            )
        ]))
        uploadRepository.recordUploadedAsset(localIdentifier: assetId, resourceType: "video", filename: "clip.mov", immichId: foreignId)

        XCTAssertTrue(try uploadRepository.albumAssetIds(for: [assetId], ownerId: "owner-1").isEmpty)
    }

    func testBackfillResolvesStandaloneVideosAndExcludesSecondaryRawResources() {
        let videoAssetId = "asset-video"
        let rawAssetId = "asset-raw"
        let livePhotoAssetId = "asset-live-photo"
        let videoId = "44444444-4444-4444-8444-444444444444"
        let rawId = "55555555-5555-4555-8555-555555555555"
        let livePhotoId = "66666666-6666-4666-8666-666666666666"
        XCTAssertTrue(repository.saveServerAssets([
            ServerAssetRecord(immichId: videoId, checksum: "video-sum", ownerId: "owner-1"),
            ServerAssetRecord(immichId: rawId, checksum: "raw-sum", ownerId: "owner-1"),
            ServerAssetRecord(immichId: livePhotoId, checksum: "live-photo-sum", ownerId: "owner-1")
        ]))
        uploadRepository.recordUploadedAsset(localIdentifier: videoAssetId, resourceType: "video", filename: "clip.mov", immichId: "unknown")
        uploadRepository.recordUploadedAsset(localIdentifier: rawAssetId, resourceType: "raw", filename: "photo.dng", immichId: "unknown")
        uploadRepository.recordUploadedAsset(localIdentifier: livePhotoAssetId, resourceType: "jpeg", filename: "photo.jpg", immichId: "unknown")
        uploadRepository.recordUploadedAsset(localIdentifier: livePhotoAssetId, resourceType: "raw", filename: "photo.dng", immichId: "unknown")
        execute("INSERT INTO hash_cache (asset_id, sha1_hash, calculated_at) VALUES ('asset-video', 'video-sum', 0);")
        execute("INSERT INTO hash_cache (asset_id, sha1_hash, calculated_at) VALUES ('asset-raw', 'raw-sum', 0);")
        execute("INSERT INTO hash_cache (asset_id, sha1_hash, calculated_at) VALUES ('asset-live-photo', 'live-photo-sum', 0);")

        let resolved = uploadRepository.getResolvedImmichIdsFromServerCache()

        XCTAssertEqual(resolved[videoAssetId], videoId)
        XCTAssertEqual(resolved[rawAssetId], rawId)
        XCTAssertEqual(resolved[livePhotoAssetId], livePhotoId)
    }

    func testAlbumAssetIdsIncludesStandaloneVideoAndRawUploadRecords() throws {
        let videoId = "77777777-7777-4777-8777-777777777777"
        let rawId = "88888888-8888-4888-8888-888888888888"
        XCTAssertTrue(repository.saveServerAssets([
            ServerAssetRecord(immichId: videoId, checksum: "video-exact", ownerId: "owner-1"),
            ServerAssetRecord(immichId: rawId, checksum: "raw-exact", ownerId: "owner-1")
        ]))
        uploadRepository.recordUploadedAsset(localIdentifier: "standalone-video", resourceType: "video", filename: "clip.mov", immichId: videoId)
        uploadRepository.recordUploadedAsset(localIdentifier: "raw-only", resourceType: "raw", filename: "photo.dng", immichId: rawId)

        let ids = try uploadRepository.albumAssetIds(
            for: ["standalone-video", "raw-only"],
            ownerId: "owner-1"
        )

        XCTAssertEqual(Set(ids), [videoId, rawId])
    }


    func testBatchVerificationMatchesPrimaryAndRAWAndQueuesMissingResources() {
        XCTAssertTrue(repository.saveServerAssets([
            ServerAssetRecord(immichId: "remote-primary", checksum: "converted",
                              sourceChecksum: "source-primary", ownerId: "owner-1"),
            ServerAssetRecord(immichId: "remote-raw", checksum: "raw-present", ownerId: "owner-1"),
            ServerAssetRecord(immichId: "foreign", checksum: "foreign-sha", ownerId: "owner-2")
        ]))
        execute("""
            INSERT INTO hash_cache
              (asset_id, sha1_hash, raw_hash, has_raw, calculated_at)
            VALUES ('source', 'source-primary', NULL, 0, 0),
                   ('raw-missing', 'source-primary', 'raw-absent', 1, 0),
                   ('raw-present', 'source-primary', 'raw-present', 1, 0),
                   ('absent', 'not-on-server', NULL, 0, 0),
                   ('foreign', 'foreign-sha', NULL, 0, 0);
            """)
        let ids = ["source", "raw-missing", "raw-present", "absent", "foreign"]
        let candidates = hashRepository.verifyHashCacheBatch(identifiers: ids, ownerId: "owner-1")
        XCTAssertNotNil(candidates)
        XCTAssertEqual(sqlCount("SELECT COUNT(*) FROM hash_cache WHERE checked_at IS NOT NULL;"), 5)
        XCTAssertEqual(sqlCount("SELECT COUNT(*) FROM hash_cache WHERE is_on_server = 1;"), 4)
        XCTAssertEqual(sqlCount("SELECT COUNT(*) FROM hash_cache WHERE has_raw = 1 AND raw_on_server = 1;"), 1)
        XCTAssertEqual(sqlCount("SELECT COUNT(*) FROM background_upload_queue;"), 2)
        XCTAssertEqual(Set(candidates?.map(\.assetId) ?? []), ["source", "raw-missing", "raw-present"])
        XCTAssertFalse(candidates?.contains(where: { $0.assetId == "foreign" }) ?? true)
    }

    func testUploadedAssetMappingsCoverPrimaryUploadsOnly() {
        execute("""
            INSERT INTO uploaded_assets (asset_id, resource_type, filename, immich_id, uploaded_at)
            VALUES ('heic', 'heic', 'IMG_1.HEIC', 'heic-still', 1),
                   ('jpeg-raw', 'jpeg', 'IMG_2.JPG', 'jpeg-still', 3),
                   ('jpeg-raw', 'raw', 'IMG_2.CR3', 'jpeg-raw-companion', 4),
                   ('live', 'video', 'IMG_3.MOV', 'live-motion', 5),
                   ('live', 'heic', 'IMG_3.HEIC', 'live-still', 6),
                   ('movie', 'video', 'IMG_4.MOV', 'movie-video', 7),
                   ('png', 'png', 'IMG_5.PNG', 'png-still', 8),
                   ('legacy', 'primary', 'IMG_6.JPG', 'legacy-primary', 9);
            """)
        let done = expectation(description: "mappings")
        var mappings: [(localIdentifier: String, immichId: String)] = []
        uploadRepository.getAllUploadedAssetMappingsAsync { mappings = $0; done.fulfill() }
        wait(for: [done], timeout: 5)

        XCTAssertEqual(Set(mappings.map { "\($0.localIdentifier)=\($0.immichId)" }), [
            "heic=heic-still", "jpeg-raw=jpeg-still",
            "live=live-still", "movie=movie-video", "png=png-still", "legacy=legacy-primary"
        ])
    }

    func testBatchVerificationKeepsCheckedAndOutsideRowsAndUsesUploadReceipt() {
        execute("""
            INSERT INTO hash_cache (asset_id, sha1_hash, calculated_at, checked_at, is_on_server)
            VALUES ('pending', 'no-match', 0, NULL, 0),
                   ('already-checked', 'no-match', 0, 123, 1),
                   ('outside-batch', 'no-match', 0, NULL, 0);
            INSERT INTO uploaded_assets (asset_id, resource_type, filename, immich_id, uploaded_at)
            VALUES ('pending', 'primary', 'image.jpg', 'uploaded', 10);
            """)
        let candidates = hashRepository.verifyHashCacheBatch(
            identifiers: ["pending", "already-checked"], ownerId: "owner-1"
        )
        XCTAssertNotNil(candidates)
        XCTAssertEqual(sqlCount("SELECT COUNT(*) FROM hash_cache WHERE asset_id='pending' AND is_on_server=1 AND checked_at IS NOT NULL;"), 1)
        XCTAssertEqual(sqlCount("SELECT COUNT(*) FROM hash_cache WHERE asset_id='already-checked' AND is_on_server=1 AND checked_at=123;"), 1)
        XCTAssertEqual(sqlCount("SELECT COUNT(*) FROM hash_cache WHERE asset_id='outside-batch' AND checked_at IS NULL;"), 1)
    }

    func testBatchMetadataCandidatePrefersReceiptAndFiltersForeignOwner() {
        XCTAssertTrue(repository.saveServerAssets([
            ServerAssetRecord(immichId: "by-hash", checksum: "checksum", iCloudId: "cloud-old", ownerId: "owner-1"),
            ServerAssetRecord(immichId: "receipt-remote", checksum: "elsewhere", iCloudId: "cloud-new", ownerId: "owner-1"),
            ServerAssetRecord(immichId: "other-owner", checksum: "other-checksum", iCloudId: nil, ownerId: "owner-2")
        ]))
        execute("""
            INSERT INTO hash_cache (asset_id, sha1_hash, calculated_at)
            VALUES ('receipt-asset', 'checksum', 0), ('other-asset', 'other-checksum', 0);
            INSERT INTO uploaded_assets (asset_id, resource_type, filename, immich_id, uploaded_at)
            VALUES ('receipt-asset', 'primary', 'photo.jpg', 'receipt-remote', 100);
            """)
        let candidates = hashRepository.verifyHashCacheBatch(
            identifiers: ["receipt-asset", "other-asset"], ownerId: "owner-1"
        )
        XCTAssertEqual(candidates?.count, 1)
        XCTAssertEqual(candidates?.first?.immichId, "receipt-remote")
        XCTAssertEqual(candidates?.first?.serverICloudId, "cloud-new")
    }

    func testBatchMetadataCandidatePrefersLivePhotoImageOverVideoReceipt() {
        XCTAssertTrue(repository.saveServerAssets([
            ServerAssetRecord(immichId: "live-image", checksum: "image-hash",
                              iCloudId: "image-cloud", ownerId: "owner-1"),
            ServerAssetRecord(immichId: "live-video", checksum: "video-hash",
                              iCloudId: "video-cloud", ownerId: "owner-1")
        ]))
        execute("""
            INSERT INTO hash_cache (asset_id, sha1_hash, calculated_at)
            VALUES ('live-photo', 'image-hash', 0),
                   ('video-only', 'video-hash', 0);
            INSERT INTO uploaded_assets
                (asset_id, resource_type, filename, immich_id, uploaded_at)
            VALUES ('live-photo', 'jpeg', 'image.heic', 'live-image', 100),
                   ('live-photo', 'video', 'image.mov', 'live-video', 101),
                   ('video-only', 'video', 'standalone.mov', 'live-video', 102);
            """)
        let candidates = hashRepository.verifyHashCacheBatch(
            identifiers: ["live-photo", "video-only"], ownerId: "owner-1"
        )
        XCTAssertEqual(candidates?.count, 2)
        let live = candidates?.first(where: { $0.assetId == "live-photo" })
        XCTAssertEqual(live?.immichId, "live-image")
        XCTAssertEqual(live?.serverICloudId, "image-cloud")
        let video = candidates?.first(where: { $0.assetId == "video-only" })
        XCTAssertEqual(video?.immichId, "live-video")
        XCTAssertEqual(video?.serverICloudId, "video-cloud")
    }

    func testAdjustmentVersionIsStagedMergedAndRetainedThroughTrash() {
        XCTAssertTrue(repository.updateAdjustmentVersions(["asset-1": "adj:100"]))
        XCTAssertTrue(repository.saveServerAssets([
            ServerAssetRecord(immichId: "asset-1", checksum: "c", iCloudId: "cloud-1", ownerId: "owner-1"),
        ]))
        XCTAssertTrue(repository.deleteServerAssets(["asset-1"], retainingMetadata: true))
        XCTAssertTrue(repository.saveServerAssets([
            ServerAssetRecord(immichId: "asset-1", checksum: "c", ownerId: "owner-1"),
        ]))

        XCTAssertEqual(
            repository.serverChecksums(forICloudGuids: ["cloud-1"], ownerId: "owner-1"),
            [VersionedServerChecksum(iCloudId: "cloud-1", adjustmentVersion: "adj:100", assetType: nil,
                                     originalFilename: nil, fileCreatedAt: nil, checksum: "c")]
        )
    }

    func testServerChecksumsRequireOwnerAndPreferSourceChecksum() {
        XCTAssertTrue(repository.saveServerAssets([
            ServerAssetRecord(immichId: "rewritten", checksum: "server", sourceChecksum: "source",
                              assetType: "IMAGE", iCloudId: "cloud-1", ownerId: "owner-1"),
            ServerAssetRecord(immichId: "unversioned", checksum: "legacy",
                              assetType: "IMAGE", iCloudId: "cloud-1", ownerId: "owner-1"),
            ServerAssetRecord(immichId: "partner", checksum: "partner",
                              assetType: "IMAGE", iCloudId: "cloud-1", ownerId: "owner-2"),
        ]))
        XCTAssertTrue(repository.updateAdjustmentVersions(["rewritten": "adj:none", "partner": "adj:none"]))

        XCTAssertEqual(
            repository.serverChecksums(forICloudGuids: ["cloud-1"], ownerId: "owner-1").sorted { $0.checksum < $1.checksum },
            [
                VersionedServerChecksum(iCloudId: "cloud-1", adjustmentVersion: nil, assetType: "IMAGE",
                                        originalFilename: nil, fileCreatedAt: nil, checksum: "legacy"),
                VersionedServerChecksum(iCloudId: "cloud-1", adjustmentVersion: "adj:none", assetType: "IMAGE",
                                        originalFilename: nil, fileCreatedAt: nil, checksum: "source"),
            ]
        )
    }

    func testServerChecksumsByICloudGuidMatchAnyLibraryPrefix() {
        XCTAssertTrue(repository.saveServerAssets([
            ServerAssetRecord(immichId: "same", checksum: "same-sum", assetType: "IMAGE",
                              iCloudId: "OLD-LIBRARY:001:GUID-1", ownerId: "owner-1"),
            ServerAssetRecord(immichId: "other", checksum: "other-sum", assetType: "IMAGE",
                              iCloudId: "OLD-LIBRARY:001:GUID-2", ownerId: "owner-1"),
            ServerAssetRecord(immichId: "partner", checksum: "partner-sum", assetType: "IMAGE",
                              iCloudId: "OLD-LIBRARY:001:GUID-1", ownerId: "owner-2"),
        ]))

        XCTAssertEqual(
            repository.serverChecksums(forICloudGuids: ["GUID-1"], ownerId: "owner-1").map(\.checksum),
            ["same-sum"]
        )
    }

    /// Another phone sharing the library can rewrite only the JPEG's iCloud ID,
    /// leaving the RAW under this phone's prefix.
    func testPairSplitAcrossDevicePrefixesIsReused() {
        XCTAssertTrue(repository.saveServerAssets([
            ServerAssetRecord(immichId: "jpeg", checksum: "jpeg-sum", originalFilename: "IMG_0001.JPG",
                              assetType: "IMAGE", iCloudId: "OTHER-PHONE:001:GUID-1", ownerId: "owner-1"),
            ServerAssetRecord(immichId: "raw", checksum: "raw-sum", originalFilename: "IMG_0001.CR3",
                              assetType: "IMAGE", iCloudId: "MY-PHONE:001:GUID-1", ownerId: "owner-1"),
        ]))
        XCTAssertTrue(repository.updateAdjustmentVersions(["jpeg": "adj:none", "raw": "adj:none"]))

        XCTAssertEqual(
            ICloudChecksumReuse.match(
                iCloudId: "MY-PHONE:001:GUID-1",
                adjustmentVersion: "adj:none",
                isVideo: false,
                candidates: repository.serverChecksums(forICloudGuids: ["GUID-1"], ownerId: "owner-1"),
                localResources: { .pair(rawFilename: "IMG_0001.CR3") }
            ),
            .reused(ICloudChecksumReuse.Hashes(primary: "jpeg-sum", raw: "raw-sum"))
        )
    }

    private func iCloudGuidLookupPlan(_ connection: SQLiteConnection) -> String {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = """
            EXPLAIN QUERY PLAN SELECT checksum FROM server_assets_cache
            WHERE \(DatabaseSchema.iCloudGuid) IN ('a', 'b') AND owner_id = 'owner-1';
            """
        guard sqlite3_prepare_v2(connection.db, sql, -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { return "" }
        return String(cString: sqlite3_column_text(statement, 3))
    }

    func testICloudGuidLookupIsIndexedAfterAFullSync() {
        XCTAssertTrue(repository.clearServerAssetsCache())
        XCTAssertTrue(repository.saveServerAssets([record(checksum: "sum", iCloudId: "MY-PHONE:001:GUID-1")]))
        XCTAssertTrue(repository.saveSyncMetadata(
            lastSyncTime: Date(), syncType: "full", userId: "owner-1", serverURL: "https://immich.example", totalAssets: 1
        ))

        let plan = iCloudGuidLookupPlan(connection)
        XCTAssertTrue(plan.contains("idx_server_cache_icloud_guid"), plan)
        XCTAssertEqual(repository.serverChecksums(forICloudGuids: ["GUID-1"], ownerId: "owner-1").map(\.checksum), ["sum"])
    }

    func testICloudGuidLookupUsesItsIndexOnFreshAndUpgradedInstalls() {
        XCTAssertTrue(iCloudGuidLookupPlan(connection).contains("idx_server_cache_icloud_guid"), iCloudGuidLookupPlan(connection))

        execute("""
            DROP INDEX idx_server_cache_icloud_guid;
            CREATE INDEX idx_server_cache_owner_id ON server_assets_cache(owner_id);
            CREATE INDEX idx_server_cache_icloud_id ON server_assets_cache(icloud_id);
            PRAGMA user_version = 18;
            """)
        let upgraded = SQLiteConnection.testing(databasePath: databaseURL.path)
        upgraded.ensureInitialized()
        XCTAssertTrue(iCloudGuidLookupPlan(upgraded).contains("idx_server_cache_icloud_guid"), iCloudGuidLookupPlan(upgraded))
        XCTAssertEqual(sqlCount("""
            SELECT COUNT(*) FROM sqlite_master
            WHERE name IN ('idx_server_cache_owner_id', 'idx_server_cache_icloud_id');
            """), 0)
    }

    func testServerChecksumsByFilenameIgnoreCaseAndCarryCaptureTime() {
        XCTAssertTrue(repository.saveServerAssets([
            ServerAssetRecord(immichId: "raw", checksum: "raw-sum", originalFilename: "IMG_0001.CR3",
                              assetType: "IMAGE", updatedAt: "2025-12-17T07:24:37.7", ownerId: "owner-1"),
            ServerAssetRecord(immichId: "partner", checksum: "partner-sum", originalFilename: "IMG_0001.CR3",
                              assetType: "IMAGE", updatedAt: "2025-12-17T07:24:37.7", ownerId: "owner-2"),
        ]))

        XCTAssertEqual(
            repository.serverChecksums(forFilenames: ["img_0001.cr3"], ownerId: "owner-1"),
            [VersionedServerChecksum(iCloudId: nil, adjustmentVersion: nil, assetType: "IMAGE",
                                     originalFilename: "IMG_0001.CR3", fileCreatedAt: "2025-12-17T07:24:37.7",
                                     checksum: "raw-sum")]
        )
    }

    func testMetadataStateProvesVersionOnlyByByteEquality() {
        XCTAssertTrue(repository.saveServerAssets([
            ServerAssetRecord(immichId: "same-bytes", checksum: "hash-a", ownerId: "owner-1"),
            ServerAssetRecord(immichId: "older-upload", checksum: "hash-old", ownerId: "owner-1"),
        ]))
        XCTAssertTrue(repository.updateAdjustmentVersions(["same-bytes": "adj:1", "older-upload": "adj:1"]))
        execute("""
            INSERT INTO hash_cache (asset_id, sha1_hash, calculated_at, asset_adjustment_version)
            VALUES ('local-a', 'hash-a', 0, 'adj:2'), ('local-b', 'hash-new', 0, 'adj:2');
            INSERT INTO uploaded_assets (asset_id, resource_type, filename, immich_id, uploaded_at)
            VALUES ('local-a', 'jpeg', 'a.jpg', 'same-bytes', 1), ('local-b', 'jpeg', 'b.jpg', 'older-upload', 1);
            """)

        // An edited asset's receipt still points at the older upload; only
        // byte equality may attach the current local version.
        let states = repository.metadataStates(for: ["same-bytes", "older-upload", "missing"])
        XCTAssertEqual(states, [
            "same-bytes": ServerMetadataState(iCloudId: nil, adjustmentVersion: "adj:1", provenAdjustmentVersion: "adj:2"),
            "older-upload": ServerMetadataState(iCloudId: nil, adjustmentVersion: "adj:1", provenAdjustmentVersion: nil),
        ])
        XCTAssertEqual(states["same-bytes"]?.needsAdjustmentTimePublish, true)
        XCTAssertEqual(states["older-upload"]?.needsAdjustmentTimePublish, false)
    }

    func testBatchMetadataCandidateVerifiesVersionOnlyOnHashMatch() {
        XCTAssertTrue(repository.saveServerAssets([
            ServerAssetRecord(immichId: "by-hash", checksum: "hash-a", ownerId: "owner-1"),
            ServerAssetRecord(immichId: "by-receipt", checksum: "elsewhere", ownerId: "owner-1"),
        ]))
        XCTAssertTrue(repository.updateAdjustmentVersions(["by-receipt": "adj:1"]))
        execute("""
            INSERT INTO hash_cache (asset_id, sha1_hash, calculated_at, asset_adjustment_version)
            VALUES ('hash-asset', 'hash-a', 0, 'adj:5'), ('receipt-asset', 'hash-b', 0, 'adj:6');
            INSERT INTO uploaded_assets (asset_id, resource_type, filename, immich_id, uploaded_at)
            VALUES ('receipt-asset', 'primary', 'b.jpg', 'by-receipt', 1);
            """)

        let candidates = hashRepository.verifyHashCacheBatch(
            identifiers: ["hash-asset", "receipt-asset"], ownerId: "owner-1"
        ) ?? []
        let byHash = candidates.first { $0.assetId == "hash-asset" }
        XCTAssertEqual(byHash?.verifiedAdjustmentVersion, "adj:5")
        XCTAssertEqual(byHash?.needsAdjustmentTimePublish, true)
        let byReceipt = candidates.first { $0.assetId == "receipt-asset" }
        XCTAssertNil(byReceipt?.verifiedAdjustmentVersion)
        XCTAssertEqual(byReceipt?.needsAdjustmentTimePublish, false)
    }

    func testOnlyANewDestinationClearsServerFlagsAndNeedsANewMatch() throws {
        let suite = "ServerAssetRepositoryTests.\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let match = InitialServerMatch(preferences: preferences)
        let background = BackgroundUploadDatabase(testingDatabasePath: databaseURL.path)
        hashRepository.saveServerVerifiedHashes([("matched", "sha", nil, nil, "adj:none")])
        XCTAssertFalse(hashRepository.hasUncheckedHashes())

        // Enabling background upload for the first time keeps what the app verified.
        XCTAssertTrue(try background.ensureDestinationIdentity("login-1", initialServerMatch: match))
        XCTAssertFalse(try background.ensureDestinationIdentity("login-1", initialServerMatch: match))
        XCTAssertTrue(background.isMatchedOnServer(assetId: "matched"))
        XCTAssertFalse(match.blocksNewUploads())

        XCTAssertTrue(try background.ensureDestinationIdentity("login-2", initialServerMatch: match))
        XCTAssertFalse(background.isMatchedOnServer(assetId: "matched"))
        XCTAssertTrue(hashRepository.hasUncheckedHashes())
        XCTAssertTrue(match.blocksNewUploads())
    }

    /// Decides which queued jobs are cancelled, so a wrong answer loses a backup.
    func testMatchedOnServerNeedsEveryPartAndNoUploadFromThisDevice() {
        let background = BackgroundUploadDatabase(testingDatabasePath: databaseURL.path)
        execute("""
            INSERT INTO hash_cache
              (asset_id, sha1_hash, calculated_at, checked_at, is_on_server, raw_hash, has_raw, raw_on_server)
            VALUES ('single', 'a', 0, 1, 1, NULL, 0, 0),
                   ('pair', 'b', 0, 1, 1, 'b-raw', 1, 1),
                   ('raw-missing', 'c', 0, 1, 1, 'c-raw', 1, 0),
                   ('unchecked', 'd', 0, NULL, 0, NULL, 0, 0),
                   ('jpeg-uploaded-here', 'e', 0, 1, 1, NULL, 0, 0);
            INSERT INTO uploaded_assets (asset_id, resource_type, filename, immich_id, uploaded_at)
            VALUES ('jpeg-uploaded-here', 'jpeg', 'e.jpg', 'remote', 1);
            """)
        XCTAssertEqual(
            ["single", "pair", "raw-missing", "unchecked", "jpeg-uploaded-here", "never-hashed"]
                .filter(background.isMatchedOnServer(assetId:)),
            ["single", "pair"]
        )
    }

    func testLivePhotoStaysNotUploadedUntilItsVideoArrives() async throws {
        let background = BackgroundUploadDatabase(testingDatabasePath: databaseURL.path)
        execute("""
            INSERT INTO server_assets_cache
              (immich_id, checksum, source_checksum, asset_type, synced_at, live_photo_video_id)
            VALUES ('s1', 'a', NULL, 'IMAGE', 0, NULL),
                   ('s2', 'rewritten', 'b', 'IMAGE', 0, NULL),
                   ('s3', 'c', NULL, 'IMAGE', 0, 'v3'),
                   ('s4', 'd', NULL, 'IMAGE', 0, NULL),
                   ('s5', 'copy', 'd', 'IMAGE', 0, 'v5'),
                   ('s6', 'e', NULL, 'IMAGE', 0, NULL),
                   ('s7', 'f', NULL, 'VIDEO', 0, NULL);
            INSERT INTO hash_cache (asset_id, sha1_hash, calculated_at, checked_at, is_on_server)
            VALUES ('no-video', 'a', 0, 1, 1), ('no-video-rewritten', 'b', 0, 1, 1), ('linked', 'c', 0, 1, 1),
                   ('another-copy-linked', 'd', 0, 1, 1), ('video-uploaded-here', 'e', 0, 1, 1),
                   ('hash-of-a-video', 'f', 0, 1, 1), ('not-on-server', 'g', 0, 1, 0), ('not-cached', 'h', 0, 1, 1);
            INSERT INTO uploaded_assets (asset_id, resource_type, filename, immich_id, uploaded_at)
            VALUES ('video-uploaded-here', 'video', 'e.mov', 'v6', 1);
            INSERT INTO local_photo_assets (asset_id) SELECT asset_id FROM hash_cache;
            INSERT OR REPLACE INTO local_photo_inventory_state (id, is_ready) VALUES (1, 1);
            """)
        let ids = ["no-video", "no-video-rewritten", "linked", "another-copy-linked", "video-uploaded-here",
                   "hash-of-a-video", "not-on-server", "not-cached", "never-hashed"]
        let missing = try XCTUnwrap(uploadRepository.livePhotosWithoutServerVideo(among: ids))
        XCTAssertEqual(missing, ["no-video", "no-video-rewritten"])
        XCTAssertEqual(hashRepository.countNotUploadedVisibleAssets(), 1)

        XCTAssertTrue(uploadRepository.markLivePhotoVideosMissing(missing, clearing: []))
        XCTAssertEqual(uploadRepository.livePhotosMarkedVideoMissing(), missing)
        XCTAssertEqual(background.getServerCopies().livePhotosWithoutVideo, missing)
        XCTAssertFalse(background.isMatchedOnServer(assetId: "no-video"))
        XCTAssertTrue(background.isMatchedOnServer(assetId: "linked"))
        XCTAssertEqual(hashRepository.countNotUploadedVisibleAssets(), 3)
        let before = await syncStatus()
        XCTAssertEqual(before["no-video"], .notUploaded)
        XCTAssertEqual(before["linked"], .uploaded)

        // The repair waits behind photos taken later, and the settled-asset prune keeps it.
        try background.enqueueAssets(missing, afterNewAssets: true)
        try background.enqueueAssets(["linked"])
        XCTAssertEqual(try background.getQueuedAssetIds(limit: 1), ["linked"])
        XCTAssertEqual(try background.getQueuedAssetsOnServer(after: nil, limit: 10).map(\.assetId), ["linked"])

        background.recordUploadedAsset(
            assetId: "no-video", resourceType: "video", filename: "a.mov", immichId: "v1",
            fileSize: 1, isDuplicate: false, marksAssetOnServer: false
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: "no-video-rewritten", resourceType: "video", filename: "b.mov", immichId: "v2"
        )
        XCTAssertEqual(uploadRepository.livePhotosMarkedVideoMissing(), [])
        XCTAssertEqual(uploadRepository.livePhotosWithoutServerVideo(among: ids), [])
        XCTAssertEqual(hashRepository.countNotUploadedVisibleAssets(), 1)
        let after = await syncStatus()
        XCTAssertEqual(after["no-video"], .uploaded)

        XCTAssertTrue(uploadRepository.markLivePhotoVideosMissing(["linked"], clearing: []))
        XCTAssertTrue(uploadRepository.markLivePhotoVideosMissing([], clearing: ["linked"]))
        XCTAssertEqual(uploadRepository.livePhotosMarkedVideoMissing(), [])
    }

    private func syncStatus() async -> PhotoStatusTable {
        await withCheckedContinuation { continuation in
            hashRepository.getAllSyncStatusAsync(uploadedResourceTypes: [:], hasServerCache: true) {
                continuation.resume(returning: $0)
            }
        }
    }

    func testUpgradeKeepsUploadedStateAndAsksForLivePhotoVideos() {
        execute("""
            INSERT INTO hash_cache (asset_id, sha1_hash, calculated_at, checked_at, is_on_server)
            VALUES ('kept', 'a', 0, 1, 1);
            INSERT INTO sync_metadata (id, last_sync_time, user_id, last_ack, server_url)
            VALUES (1, 1, 'owner-1', 'AssetV2|1', 'https://immich.example');
            ALTER TABLE hash_cache DROP COLUMN live_video_missing;
            ALTER TABLE server_assets_cache DROP COLUMN live_photo_video_id;
            ALTER TABLE sync_metadata DROP COLUMN has_live_photo_videos;
            PRAGMA user_version = 19;
            """)
        let upgraded = SQLiteConnection.testing(databasePath: databaseURL.path)
        upgraded.ensureInitialized()

        let metadata = ServerAssetRepository(connection: upgraded).getSyncMetadata()
        XCTAssertEqual(metadata?.lastAck, "AssetV2|1")
        XCTAssertEqual(metadata?.hasLivePhotoVideos, false)
        XCTAssertFalse(HashCacheRepository(connection: upgraded).hasUncheckedHashes())
        XCTAssertEqual(UploadRecordRepository(connection: upgraded).livePhotosMarkedVideoMissing(), [])
    }

    private func serverId(_ number: Int) -> String { String(format: "00000000-0000-0000-0000-%012d", number) }

    /// `second` is the capture time within one minute.
    private func timelineRecord(
        _ number: Int, second: Int, fraction: String = "250", checksum: String? = nil, source: String? = nil,
        file: String = "IMG.HEIC", type: String = "IMAGE", cloud: String? = nil, owner: String = "owner-1",
        visibility: String? = "timeline"
    ) -> ServerAssetRecord {
        var record = ServerAssetRecord(
            immichId: serverId(number), checksum: checksum ?? "server-\(number)", sourceChecksum: source,
            originalFilename: file, assetType: type,
            updatedAt: String(format: "2026-12-01T00:00:%02d.\(fraction)Z", second), iCloudId: cloud, ownerId: owner
        )
        if let visibility {
            record.display = ServerAssetDisplay(
                visibility: visibility, isFavorite: number == 6, width: 40, height: 30,
                durationMilliseconds: type == "VIDEO" ? 1_500 : nil, imageVersion: Int64(-number)
            )
        }
        return record
    }

    private func saveSyncedAccount(at date: Date = Date()) {
        XCTAssertTrue(repository.saveSyncMetadata(
            lastSyncTime: date, syncType: "full", userId: "owner-1", serverURL: "https://immich.example", totalAssets: 1
        ))
    }

    func testServerOnlyAssetsLeaveOutWhatThisDeviceHas() throws {
        execute("""
            INSERT INTO hash_cache (asset_id, sha1_hash, raw_hash, calculated_at)
            VALUES ('local-1', 'hash-1', NULL, 0), ('local-3', 'hash-3', NULL, 0), ('local-5', 'hash-5', 'raw-5', 0),
                   ('local-14', 'hash-14', NULL, 0);
            """)
        uploadRepository.recordUploadedAsset(
            localIdentifier: "local-4", resourceType: "primary", filename: "IMG.HEIC", immichId: serverId(4)
        )
        XCTAssertTrue(repository.saveServerAssets([
            timelineRecord(1, second: 1, checksum: "hash-1", cloud: "THIS-PHONE:001:GUID-1"),
            // An older version of the same iCloud photo, uploaded by another device.
            timelineRecord(2, second: 2, cloud: "OTHER-PHONE:001:GUID-1"),
            timelineRecord(3, second: 3, source: "hash-3"),
            timelineRecord(4, second: 4),
            timelineRecord(5, second: 5, checksum: "raw-5", file: "IMG.DNG"),
            timelineRecord(6, second: 6, cloud: "OTHER-PHONE:001:GUID-6"),
            timelineRecord(7, second: 6, file: "IMG.CR3"),
            timelineRecord(8, second: 8, file: "IMG.cr3"),
            timelineRecord(9, second: 9, file: "IMG.MOV", type: "VIDEO", visibility: "hidden"),
            timelineRecord(10, second: 10, visibility: "archive"),
            timelineRecord(11, second: 11, owner: "partner"),
            timelineRecord(12, second: 12, file: "clip.mp4", type: "VIDEO"),
            timelineRecord(13, second: 13, visibility: nil),
            // The version this device has is archived, another one is not.
            timelineRecord(14, second: 14, checksum: "hash-14", cloud: "THIS-PHONE:001:GUID-14", visibility: "archive"),
            timelineRecord(15, second: 15, cloud: "OTHER-PHONE:001:GUID-14"),
            // An archived photo does not stand for the RAW file that is still in the timeline.
            timelineRecord(16, second: 16, visibility: "archive"),
            timelineRecord(17, second: 16, file: "IMG.DNG"),
        ]))
        XCTAssertNil(repository.serverOnlyAssets(syncedSince: nil), "no account has been synced yet")
        // Whole seconds are read back from the database unchanged.
        let login = Date(timeIntervalSince1970: 1_800_000_000)
        saveSyncedAccount(at: login)

        let assets = try XCTUnwrap(repository.serverOnlyAssets(syncedSince: login))

        XCTAssertEqual(assets.map(\.serverId), [serverId(17), serverId(12), serverId(8), serverId(6)])
        XCTAssertEqual(assets.map(\.isVideo), [false, true, false, false])
        XCTAssertEqual(assets.map(\.isFavorite), [false, false, false, true])
        XCTAssertEqual(assets.map(\.duration), [0, 1.5, 0, 0])
        XCTAssertEqual(assets.map(\.imageVersion), [-17, -12, -8, -6])
        XCTAssertEqual(assets[0].width, 40)
        XCTAssertEqual(assets[0].height, 30)

        // Until the new login has synced, the cache may hold another account.
        XCTAssertNil(repository.serverOnlyAssets(syncedSince: login.addingTimeInterval(1)))

        // Deleting the photo from the device leaves only the server copy.
        execute("DELETE FROM hash_cache WHERE asset_id = 'local-3';")
        XCTAssertEqual(repository.serverOnlyAssets(syncedSince: nil)?.last?.serverId, serverId(3))
    }

    /// Photos taken in the same second are compared, and the viewer shows the minute.
    func testServerOnlyAssetsKeepTheExactCaptureTime() throws {
        XCTAssertTrue(repository.saveServerAssets((0..<120).map {
            timelineRecord($0 + 1, second: $0 % 60, fraction: $0 < 60 ? "000" : "999")
        }))
        saveSyncedAccount()

        let assets = try XCTUnwrap(repository.serverOnlyAssets(syncedSince: nil))

        let minute = try Date.ISO8601FormatStyle().parse("2026-12-01T00:00:00Z").timeIntervalSince1970
        let expected = (0..<60).flatMap { [minute + Double($0), minute + Double($0) + 0.999] }
        XCTAssertEqual(
            assets.map(\.creationDate).sorted(), expected.map { Date(timeIntervalSince1970: $0) }
        )
    }

    func testServerOnlyAssetsReadEveryPage() {
        let count = 10_001
        XCTAssertTrue(repository.saveServerAssets((1...count).map { timelineRecord($0, second: $0 % 60) }))
        saveSyncedAccount()

        let assets = repository.serverOnlyAssets(syncedSince: nil) ?? []

        XCTAssertEqual(Set(assets.map(\.id)).count, count)
        XCTAssertTrue(zip(assets, assets.dropFirst()).allSatisfy { $0.creationDate >= $1.creationDate })
    }

    func testServerOnlyAssetsAreKeptForTheNextLaunch() throws {
        let login = Date(timeIntervalSince1970: 1_800_000_000)
        saveSyncedAccount(at: login)
        XCTAssertTrue(repository.saveServerAssets((1...7).map {
            timelineRecord($0, second: $0 / 2, type: $0 == 5 ? "VIDEO" : "IMAGE")
        }))
        // A wrong camera clock; its fraction of a second does not survive a conversion to 1970-based time.
        let oldest = RemoteAsset(
            id: UUID(), creationDate: Date(timeIntervalSinceReferenceDate: -978_307_199.123_456_7), width: 1, height: 2,
            durationMilliseconds: 0, isVideo: false, isFavorite: false, imageVersion: .min
        )
        let assets = try XCTUnwrap(repository.serverOnlyAssets(syncedSince: nil)) + [oldest]
        XCTAssertEqual(assets.count, 8)
        repository.saveServerOnlyAssets(assets)

        let relaunched = ServerAssetRepository(connection: SQLiteConnection.testing(databasePath: databaseURL.path))
        XCTAssertEqual(relaunched.savedServerOnlyAssets(syncedSince: login), assets)

        // One photo changed on the server, and two are gone.
        let first = assets[0]
        let edited = RemoteAsset(
            id: first.id, creationDate: first.creationDate, width: first.width, height: first.height,
            durationMilliseconds: 0, isVideo: false, isFavorite: true, imageVersion: 99
        )
        let changed = [edited] + assets[2...6]
        relaunched.saveServerOnlyAssets(changed)
        XCTAssertEqual(relaunched.savedServerOnlyAssets(syncedSince: login), changed)

        // Another login can be another account, until its first sync.
        XCTAssertEqual(relaunched.savedServerOnlyAssets(syncedSince: login.addingTimeInterval(1)), [])
        // The sync of another account starts by clearing the cache.
        XCTAssertTrue(relaunched.clearServerAssetsCache())
        saveSyncedAccount(at: login)
        XCTAssertEqual(relaunched.savedServerOnlyAssets(syncedSince: login), [])
    }

    func testUpgradeAsksForServerAssetsAgainToDescribeThem() {
        saveSyncedAccount()
        XCTAssertEqual(repository.getSyncMetadata()?.hasLivePhotoVideos, true)
        execute("""
            ALTER TABLE server_assets_cache DROP COLUMN visibility;
            ALTER TABLE server_assets_cache DROP COLUMN is_favorite;
            ALTER TABLE server_assets_cache DROP COLUMN width;
            ALTER TABLE server_assets_cache DROP COLUMN height;
            ALTER TABLE server_assets_cache DROP COLUMN duration_ms;
            ALTER TABLE server_assets_cache DROP COLUMN image_version;
            DROP TABLE server_only_assets;
            INSERT INTO server_assets_cache (immich_id, checksum, owner_id, updated_at, synced_at)
            VALUES ('\(serverId(1))', 'sum', 'owner-1', '2026-12-01T00:00:00Z', 0);
            PRAGMA user_version = 20;
            """)
        let upgraded = ServerAssetRepository(connection: SQLiteConnection.testing(databasePath: databaseURL.path))

        XCTAssertEqual(upgraded.getSyncMetadata()?.hasLivePhotoVideos, false)

        XCTAssertTrue(upgraded.saveServerAssets([timelineRecord(1, second: 1)], syncType: "delta"))
        XCTAssertNil(upgraded.serverOnlyAssets(syncedSince: nil), "others can still lack their details")
        XCTAssertTrue(upgraded.saveDetailsReceive(nil))
        let assets = upgraded.serverOnlyAssets(syncedSince: nil) ?? []
        XCTAssertEqual(assets.map(\.serverId), [serverId(1)])
        upgraded.saveServerOnlyAssets(assets)
        XCTAssertEqual(upgraded.savedServerOnlyAssets(syncedSince: nil), assets)
    }

    func testMetadataRetryInvalidatesOnlyRequestedLocalHashes() async {
        execute("""
            INSERT INTO hash_cache (asset_id, sha1_hash, calculated_at, checked_at)
            VALUES ('first', 'h1', 0, 10),
                   ('second', 'h2', 0, 11),
                   ('third', 'h3', 0, 12);
            """)
        XCTAssertTrue(hashRepository.invalidateHashChecksForLocalIdentifiers(["first", "third", "first"]))
        let dirty = await uncheckedHashIds()
        XCTAssertEqual(Set(dirty), ["first", "third"])
        XCTAssertEqual(sqlCount("SELECT COUNT(*) FROM hash_cache WHERE asset_id='second' AND checked_at=11;"), 1)
        XCTAssertTrue(hashRepository.invalidateHashChecksForLocalIdentifiers([]))
        let stillDirty = await uncheckedHashIds()
        XCTAssertEqual(Set(stillDirty), ["first", "third"])
    }

    func testMetadataRetrySpansSqliteParameterBatches() {
        let identifiers = (0..<625).map { "retry-\($0)" }
        connection.dbQueue.sync {
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(
                connection.db,
                "INSERT INTO hash_cache (asset_id, sha1_hash, calculated_at, checked_at) VALUES (?, ?, 0, 10);",
                -1, &statement, nil
            ), SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for id in identifiers {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                sqlite3_bind_text(statement, 1, id, -1, transient)
                sqlite3_bind_text(statement, 2, id, -1, transient)
                XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
            }
        }
        XCTAssertTrue(hashRepository.invalidateHashChecksForLocalIdentifiers(identifiers))
        XCTAssertEqual(sqlCount("SELECT COUNT(*) FROM hash_cache WHERE checked_at IS NULL;"), 625)
    }

    func testCompletedNegativeMatchesAreNotRecheckedWithoutServerDelta() async {
        execute("""
            INSERT INTO hash_cache (asset_id, sha1_hash, calculated_at, checked_at)
            VALUES ('existing-negative', 'sha-negative', 0, 100);
        """)
        let before = await uncheckedHashIds()
        XCTAssertTrue(before.isEmpty)
        XCTAssertTrue(hashRepository.invalidateHashChecksForServerChanges(
            checksums: [], fullReset: false
        ))
        let after = await uncheckedHashIds()
        XCTAssertTrue(after.isEmpty)
    }

    func testDeltaInvalidatesOnlyMatchingPrimaryAndRawHashes() async {
        execute("""
            INSERT INTO hash_cache
                (asset_id, sha1_hash, raw_hash, has_raw, is_on_server, calculated_at, checked_at)
            VALUES
                ('primary', 'sha-new', NULL, 0, 0, 0, 100),
                ('raw-companion', 'sha-other', 'raw-new', 1, 1, 0, 100),
                ('unrelated', 'sha-stable', NULL, 0, 0, 0, 100);
        """)
        XCTAssertTrue(hashRepository.invalidateHashChecksForServerChanges(
            checksums: ["sha-new", "raw-new"], fullReset: false
        ))
        let dirty = await uncheckedHashIds()
        XCTAssertEqual(Set(dirty), ["primary", "raw-companion"])
    }

    func testFullResetRetainsComputedHashes() async {
        execute("""
            INSERT INTO hash_cache (asset_id, sha1_hash, calculated_at, checked_at)
            VALUES ('first', 'sha-first', 0, 100), ('second', 'sha-second', 0, 100);
        """)
        XCTAssertTrue(hashRepository.invalidateHashChecksForServerChanges(
            checksums: [], fullReset: true
        ))
        let dirty = await uncheckedHashIds()
        XCTAssertEqual(Set(dirty), ["first", "second"])
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(
            connection.db, "SELECT sha1_hash FROM hash_cache WHERE asset_id='first';",
            -1, &statement, nil
        ), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(String(cString: sqlite3_column_text(statement, 0)), "sha-first")
    }

    func testFullLibrarySnapshotPrunesEvenAlreadyCheckedOrphans() {
        execute("""
            INSERT INTO hash_cache (asset_id, sha1_hash, calculated_at, checked_at, asset_modification_date)
            VALUES ('still-local', 'sha-a', 0, 100, 100), ('photo-deleted', 'sha-b', 0, 100, 100);
        """)
        uploadRepository.recordUploadedAsset(
            localIdentifier: "photo-deleted", resourceType: "primary",
            filename: "deleted.jpg", immichId: "remote-asset"
        )
        hashRepository.resetCacheForModifiedAssets(
            snapshots: [PhotoAssetSnapshot(
                localIdentifier: "still-local", modificationDate: Date(timeIntervalSince1970: 100)
            )],
            pruneOrphans: true
        )
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: "photo-deleted"))
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: "still-local"))
        XCTAssertFalse(uploadRepository.isAnyResourceUploaded(localIdentifier: "photo-deleted"))
    }

    func testLimitedLibrarySnapshotDoesNotPruneInvisibleAssets() {
        execute("""
            INSERT INTO hash_cache (asset_id, sha1_hash, calculated_at, checked_at)
            VALUES ('hidden-but-existing', 'sha-a', 0, 100);
        """)
        hashRepository.resetCacheForModifiedAssets(
            snapshots: [PhotoAssetSnapshot(localIdentifier: "visible", modificationDate: nil)],
            pruneOrphans: false
        )
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: "hidden-but-existing"))
    }

    func testEmptyFullLibraryPrunesFinalOrphan() {
        execute("""
            INSERT INTO hash_cache (asset_id, sha1_hash, calculated_at, checked_at)
            VALUES ('deleted-last-photo', 'sha-last', 0, 100);
        """)
        hashRepository.resetCacheForModifiedAssets(snapshots: [], pruneOrphans: true)
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: "deleted-last-photo"))
    }

    func testFullSnapshotPrunesMissingBackgroundQueueAndPreservesHiddenPhotos() {
        execute("""
            INSERT INTO hash_cache (asset_id, sha1_hash, calculated_at, checked_at, asset_modification_date)
            VALUES ('visible', 'sha-visible', 0, 100, 100),
                   ('hidden', 'sha-hidden', 0, 100, NULL),
                   ('deleted', 'sha-deleted', 0, 100, NULL);
            INSERT INTO background_upload_queue (asset_id, enqueued_at)
            VALUES ('visible', 1), ('hidden', 1), ('deleted', 1), ('queue-only-deleted', 1);
            INSERT INTO upload_jobs (asset_id, resource_type, filename, status, created_at, updated_at)
            VALUES ('deleted', 'primary', 'old.jpg', 'pending', 0, 0),
                   ('queue-only-deleted', 'raw', 'old.dng', 'failed', 0, 0),
                   ('hidden', 'primary', 'hidden.jpg', 'pending', 0, 0);
        """)
        let fullSnapshots = [
            PhotoAssetSnapshot(localIdentifier: "visible", modificationDate: Date(timeIntervalSince1970: 100)),
            PhotoAssetSnapshot(localIdentifier: "hidden", modificationDate: nil, isHidden: true)
        ]
        XCTAssertEqual(PhotoAssetSnapshot.visibleIdentifiers(in: fullSnapshots), ["visible"])
        hashRepository.resetCacheForModifiedAssets(snapshots: fullSnapshots, pruneOrphans: true)

        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: "visible"))
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: "hidden"))
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: "deleted"))
        XCTAssertEqual(queuedIds(), ["hidden", "visible"])
        XCTAssertEqual(jobIds(), ["hidden"])
    }

    func testModifiedAssetPreservesBackgroundQueue() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "modified", primaryHash: "before",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100),
            adjustmentVersion: "resource-v1"
        )
        execute("INSERT INTO background_upload_queue (asset_id, enqueued_at) VALUES ('modified', 1);")
        hashRepository.resetCacheForModifiedAssets(
            snapshots: [
                PhotoAssetSnapshot(
                    localIdentifier: "modified",
                    modificationDate: Date(timeIntervalSince1970: 110),
                    adjustmentVersion: "resource-v2"
                )
            ],
            pruneOrphans: true
        )
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: "modified"))
        XCTAssertEqual(queuedIds(), ["modified"])
    }

    func testHiddenOnlyFullSnapshotDoesNotDeleteHiddenCache() {
        execute("""
            INSERT INTO hash_cache (asset_id, sha1_hash, calculated_at, checked_at)
            VALUES ('hidden', 'sha-hidden', 0, 100), ('deleted', 'sha-deleted', 0, 100);
        """)
        hashRepository.resetCacheForModifiedAssets(
            snapshots: [
                PhotoAssetSnapshot(localIdentifier: "hidden", modificationDate: nil, isHidden: true)
            ],
            pruneOrphans: true
        )
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: "hidden"))
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: "deleted"))
    }

    func testQueueDeleteErrorRollsBackCacheAndReceiptCleanup() {
        execute("""
            INSERT INTO hash_cache (asset_id, sha1_hash, calculated_at, checked_at)
            VALUES ('deleted', 'sha-deleted', 0, 100);
            INSERT INTO background_upload_queue (asset_id, enqueued_at) VALUES ('deleted', 1);
            CREATE TRIGGER block_queue_deletion BEFORE DELETE ON background_upload_queue
            BEGIN SELECT RAISE(ABORT, 'simulated queue failure'); END;
        """)
        uploadRepository.recordUploadedAsset(
            localIdentifier: "deleted", resourceType: "primary",
            filename: "deleted.jpg", immichId: "remote-id"
        )
        hashRepository.resetCacheForModifiedAssets(snapshots: [], pruneOrphans: true)
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: "deleted"))
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: "deleted"))
        XCTAssertEqual(queuedIds(), ["deleted"])
    }


    // MARK: - Persistent Local PhotoKit Inventory

    func testLocalPhotoCountRequiresCompletedBaseline() {
        XCTAssertFalse(hashRepository.isLocalPhotoInventoryReady())
        XCTAssertNil(hashRepository.countNotUploadedVisibleAssets())

        XCTAssertTrue(hashRepository.beginLocalPhotoInventoryBootstrap())
        XCTAssertTrue(hashRepository.appendLocalPhotoInventoryBatch([
            (identifier: "visible", isHidden: false, isBurstFrame: false),
            (identifier: "hidden", isHidden: true, isBurstFrame: false)
        ]))
        // An interrupted baseline must NEVER expose its partial count.
        XCTAssertNil(hashRepository.countNotUploadedVisibleAssets())
        XCTAssertNil(hashRepository.notUploadedVisibleAssets())
        XCTAssertTrue(hashRepository.finishLocalPhotoInventoryBootstrap())
        XCTAssertTrue(hashRepository.isLocalPhotoInventoryReady())
        XCTAssertEqual(hashRepository.countNotUploadedVisibleAssets(), 1)

        XCTAssertTrue(hashRepository.beginLocalPhotoInventoryBootstrap())
        XCTAssertNil(hashRepository.countNotUploadedVisibleAssets())
        XCTAssertTrue(hashRepository.appendLocalPhotoInventoryBatch([
            (identifier: "new-only", isHidden: false, isBurstFrame: false)
        ]))
        XCTAssertTrue(hashRepository.finishLocalPhotoInventoryBootstrap())
        XCTAssertEqual(hashRepository.countNotUploadedVisibleAssets(), 1)
        XCTAssertEqual(ids(for: "SELECT asset_id FROM local_photo_assets;"), ["new-only"])
    }

    func testLocalPhotoCountExcludesNonRepresentativeBurstFrames() {
        XCTAssertTrue(hashRepository.beginLocalPhotoInventoryBootstrap())
        XCTAssertTrue(hashRepository.appendLocalPhotoInventoryBatch([
            (identifier: "burst-representative", isHidden: false, isBurstFrame: false),
            (identifier: "burst-frame", isHidden: false, isBurstFrame: true)
        ]))
        XCTAssertTrue(hashRepository.finishLocalPhotoInventoryBootstrap())
        // The grid shows only the representative, so the badge must match it.
        XCTAssertEqual(hashRepository.countNotUploadedVisibleAssets(), 1)

        // A later PhotoKit read can change which frame represents the burst.
        hashRepository.reconcileForegroundPendingAssets(snapshots: [
            PhotoAssetSnapshot(localIdentifier: "burst-representative", modificationDate: nil, isBurstFrame: true),
            PhotoAssetSnapshot(localIdentifier: "burst-frame", modificationDate: nil, isBurstFrame: false)
        ])
        XCTAssertEqual(
            ids(for: "SELECT asset_id FROM local_photo_assets WHERE is_burst_frame = 0;"),
            ["burst-frame"]
        )
        XCTAssertEqual(hashRepository.countNotUploadedVisibleAssets(), 1)
    }

    func testInventoryRemainsUnreadyWhilePersistedDeltaReplays() {
        // This models an upgraded database with an old PhotoKit cursor.
        XCTAssertTrue(hashRepository.beginLocalPhotoInventoryBootstrap())
        XCTAssertTrue(hashRepository.appendLocalPhotoInventoryBatch([
            (identifier: "kept", isHidden: false, isBurstFrame: false),
            (identifier: "deleted", isHidden: false, isBurstFrame: false)
        ]))
        XCTAssertFalse(hashRepository.isLocalPhotoInventoryReady())
        XCTAssertNil(hashRepository.countNotUploadedVisibleAssets())

        // A committed journal window must not implicitly publish inventory
        // readiness, even if it persisted its own new cursor successfully.
        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [PhotoAssetSnapshot(
                localIdentifier: "inserted", modificationDate: nil
            )],
            pendingIdentifiers: ["inserted"],
            deletedIdentifiers: ["deleted"],
            tokenData: Data([4]), bootstrap: false
        ))
        XCTAssertFalse(hashRepository.isLocalPhotoInventoryReady())
        XCTAssertNil(hashRepository.countNotUploadedVisibleAssets())
        XCTAssertEqual(hashRepository.loadForegroundPhotoToken(), Data([4]))

        XCTAssertTrue(hashRepository.finishLocalPhotoInventoryBootstrap())
        XCTAssertEqual(hashRepository.countNotUploadedVisibleAssets(), 2)
        XCTAssertEqual(ids(for: "SELECT asset_id FROM local_photo_assets ORDER BY asset_id;"),
                       ["inserted", "kept"])
        XCTAssertTrue(hashRepository.invalidateLocalPhotoInventory())
        XCTAssertNil(hashRepository.countNotUploadedVisibleAssets())
    }

    func testRecoveredPendingPhotoCreatesVisibleInventoryEvenWithoutAdjustmentVersion() {
        XCTAssertTrue(hashRepository.beginLocalPhotoInventoryBootstrap())
        XCTAssertTrue(hashRepository.finishLocalPhotoInventoryBootstrap())
        execute("INSERT INTO foreground_photo_pending_assets(asset_id) VALUES ('late-photo');")
        XCTAssertEqual(hashRepository.countNotUploadedVisibleAssets(), 0)
        let retained = hashRepository.reconcileForegroundPendingAssets(snapshots: [
            PhotoAssetSnapshot(localIdentifier: "late-photo", modificationDate: nil)
        ])
        XCTAssertEqual(retained, ["late-photo"])
        XCTAssertEqual(hashRepository.countNotUploadedVisibleAssets(), 1)
        XCTAssertEqual(ids(for: "SELECT asset_id FROM local_photo_assets;"), ["late-photo"])
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), ["late-photo"])
    }

    func testRecoveredHiddenPhotoHidesInventoryAndAcknowledgesPending() {
        XCTAssertTrue(hashRepository.beginLocalPhotoInventoryBootstrap())
        XCTAssertTrue(hashRepository.appendLocalPhotoInventoryBatch([
            (identifier: "late-hidden", isHidden: false, isBurstFrame: false)
        ]))
        XCTAssertTrue(hashRepository.finishLocalPhotoInventoryBootstrap())
        execute("INSERT INTO foreground_photo_pending_assets(asset_id) VALUES ('late-hidden');")
        XCTAssertEqual(hashRepository.countNotUploadedVisibleAssets(), 1)

        XCTAssertTrue(hashRepository.discardForegroundPendingIdentifiers(["late-hidden"]))
        XCTAssertEqual(hashRepository.countNotUploadedVisibleAssets(), 0)
        XCTAssertTrue(hashRepository.getPendingForegroundPhotoIdentifiers().isEmpty)
        XCTAssertEqual(sqlCount(
            "SELECT COUNT(*) FROM local_photo_assets WHERE asset_id = 'late-hidden' AND is_hidden = 1;"
        ), 1)
    }

    func testFailedHiddenAcknowledgementRollsBackInventory() {
        XCTAssertTrue(hashRepository.beginLocalPhotoInventoryBootstrap())
        XCTAssertTrue(hashRepository.appendLocalPhotoInventoryBatch([
            (identifier: "hidden-pending", isHidden: false, isBurstFrame: false)
        ]))
        XCTAssertTrue(hashRepository.finishLocalPhotoInventoryBootstrap())
        execute("""
            INSERT INTO foreground_photo_pending_assets(asset_id) VALUES ('hidden-pending');
            CREATE TRIGGER fail_hidden_pending_delete
            BEFORE DELETE ON foreground_photo_pending_assets
            BEGIN SELECT RAISE(ABORT, 'simulated deletion failure'); END;
            """)
        XCTAssertFalse(hashRepository.discardForegroundPendingIdentifiers(["hidden-pending"]))
        XCTAssertEqual(hashRepository.countNotUploadedVisibleAssets(), 1)
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), ["hidden-pending"])
        XCTAssertEqual(sqlCount(
            "SELECT COUNT(*) FROM local_photo_assets WHERE asset_id = 'hidden-pending' AND is_hidden = 0;"
        ), 1)
    }

    func testSQLiteLocalCountMatchesPendingReceiptsAndRAWPairSemantics() {
        XCTAssertTrue(hashRepository.beginLocalPhotoInventoryBootstrap())
        let ids = ["primary-done", "raw-partial", "raw-receipt", "receipt", "pending", "new", "hidden"]
        XCTAssertTrue(hashRepository.appendLocalPhotoInventoryBatch(
            ids.map { (identifier: $0, isHidden: $0 == "hidden", isBurstFrame: false) }
        ))
        XCTAssertTrue(hashRepository.finishLocalPhotoInventoryBootstrap())
        execute("""
            INSERT INTO hash_cache
                (asset_id, sha1_hash, calculated_at, checked_at, is_on_server, has_raw, raw_on_server)
            VALUES
                ('primary-done', 'sha-1', 0, 100, 1, 0, 0),
                ('raw-partial', 'sha-2', 0, 100, 1, 1, 0),
                ('raw-receipt', 'sha-3', 0, 100, 1, 1, 0),
                ('receipt', 'sha-4', 0, 100, 0, 0, 0),
                ('pending', 'sha-5', 0, NULL, 1, 0, 0);
            INSERT INTO uploaded_assets
                (asset_id, resource_type, filename, immich_id, uploaded_at)
            VALUES
                ('raw-receipt', 'raw', 'a.dng', 'immich-raw', 10),
                ('receipt', 'jpeg', 'a.jpeg', 'immich-primary', 10);
            INSERT INTO server_assets_cache(immich_id, checksum, synced_at)
            VALUES ('remote', 'remote-sha', 10);
            """)
        // Pending is unchecked with a server cache; new has no hash.
        XCTAssertEqual(hashRepository.countNotUploadedVisibleAssets(), 3)
        XCTAssertEqual(hashRepository.notUploadedVisibleAssets()?.sorted(), ["new", "pending", "raw-partial"])
        execute("DELETE FROM server_assets_cache;")
        XCTAssertEqual(hashRepository.countNotUploadedVisibleAssets(), 2)
        execute("UPDATE hash_cache SET raw_on_server = 1 WHERE asset_id = 'raw-partial';")
        XCTAssertEqual(hashRepository.countNotUploadedVisibleAssets(), 1)
    }

    func testLegacyNullableHashFlagsCountAsNotUploaded() {
        XCTAssertTrue(hashRepository.beginLocalPhotoInventoryBootstrap())
        XCTAssertTrue(hashRepository.appendLocalPhotoInventoryBatch([
            (identifier: "legacy", isHidden: false, isBurstFrame: false)
        ]))
        XCTAssertTrue(hashRepository.finishLocalPhotoInventoryBootstrap())
        execute("""
            INSERT INTO hash_cache(asset_id, sha1_hash, calculated_at,
                                   checked_at, is_on_server, has_raw)
            VALUES ('legacy', 'old-hash', 0, 1, NULL, NULL);
            """)
        XCTAssertEqual(hashRepository.countNotUploadedVisibleAssets(), 1)
    }

    func testLocalInventoryAndPhotoKitDeltaCommitTogether() {
        let initial = [
            PhotoAssetSnapshot(localIdentifier: "visible", modificationDate: nil),
            PhotoAssetSnapshot(localIdentifier: "deleted", modificationDate: nil),
            PhotoAssetSnapshot(localIdentifier: "hidden", modificationDate: nil, isHidden: true)
        ]
        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: initial,
            pendingIdentifiers: ["visible", "deleted"],
            deletedIdentifiers: [], tokenData: Data([1]), bootstrap: true
        ))
        XCTAssertTrue(hashRepository.isLocalPhotoInventoryReady())
        XCTAssertEqual(hashRepository.countNotUploadedVisibleAssets(), 2)

        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [
                PhotoAssetSnapshot(localIdentifier: "visible", modificationDate: nil, isHidden: true),
                PhotoAssetSnapshot(localIdentifier: "new", modificationDate: nil)
            ],
            pendingIdentifiers: ["visible", "new"],
            deletedIdentifiers: ["deleted"], tokenData: Data([2]), bootstrap: false
        ))
        XCTAssertEqual(hashRepository.countNotUploadedVisibleAssets(), 1)
        XCTAssertEqual(ids(for: "SELECT asset_id FROM local_photo_assets ORDER BY asset_id;"),
                       ["hidden", "new", "visible"])
        XCTAssertEqual(sqlCount("SELECT COUNT(*) FROM local_photo_assets WHERE is_hidden = 1;"), 2)
        XCTAssertEqual(hashRepository.loadForegroundPhotoToken(), Data([2]))
    }

    private func queuedIds() -> [String] {
        ids(for: "SELECT asset_id FROM background_upload_queue ORDER BY asset_id;")
    }

    private func jobIds() -> [String] {
        ids(for: "SELECT asset_id FROM upload_jobs ORDER BY asset_id;")
    }

    private func ids(for sql: String) -> [String] {
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(connection.db, sql, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        var result: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            result.append(String(cString: sqlite3_column_text(statement, 0)))
        }
        return result
    }

    func testRemoteDeletionPrunesOnlyMatchingUploadReceipts() {
        XCTAssertTrue(repository.saveServerAssets([record(checksum: "sha-deleted", iCloudId: nil)]))
        uploadRepository.recordUploadedAsset(
            localIdentifier: "deleted-local", resourceType: "primary",
            filename: "old.jpg", immichId: "asset-1"
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: "other-local", resourceType: "primary",
            filename: "other.jpg", immichId: "other-server-id"
        )
        XCTAssertTrue(repository.deleteServerAssets(["asset-1"]))
        XCTAssertFalse(uploadRepository.isAnyResourceUploaded(localIdentifier: "deleted-local"))
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: "other-local"))
    }

    func testVerifiedReusedHashesSkipServerCheckAndMarkBothResourcesOnServer() async {
        hashRepository.saveServerVerifiedHashes([
            ("reused-pair", "primary-1", "raw-1", nil, "adj:none"),
            ("reused-single", "primary-2", nil, nil, "adj:none"),
        ])
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "hashed-pair", primaryHash: "primary-3", rawHash: "raw-3",
            hasRAW: true, modificationDate: nil, adjustmentVersion: "adj:none"
        )

        let unchecked = await uncheckedHashIds()
        XCTAssertEqual(unchecked, ["hashed-pair"])

        let flags = connection.dbQueue.sync { () -> [String: [Int32]] in
            var statement: OpaquePointer?
            sqlite3_prepare_v2(
                connection.db,
                "SELECT asset_id, is_on_server, raw_on_server, has_raw FROM hash_cache;",
                -1, &statement, nil
            )
            defer { sqlite3_finalize(statement) }
            var result: [String: [Int32]] = [:]
            while sqlite3_step(statement) == SQLITE_ROW {
                result[String(cString: sqlite3_column_text(statement, 0))] = [
                    sqlite3_column_int(statement, 1),
                    sqlite3_column_int(statement, 2),
                    sqlite3_column_int(statement, 3),
                ]
            }
            return result
        }
        XCTAssertEqual(flags["reused-pair"], [1, 1, 1])
        XCTAssertEqual(flags["reused-single"], [1, 0, 0])
        XCTAssertEqual(flags["hashed-pair"], [0, 0, 1])
    }

    private func uncheckedHashIds() async -> [String] {
        await withCheckedContinuation { continuation in
            hashRepository.getMultiResourceHashesNotFullyOnServerAsync { records in
                continuation.resume(returning: records.map(\.assetId))
            }
        }
    }

    func testForegroundJournalBatchCoalescesRepeatedUpdatesAndUsesLastToken() throws {
        var batch = PhotoChangeWindow()
        batch.append(affected: ["photo-a"], deleted: [], tokenData: Data([1]))
        batch.append(affected: ["photo-a", "photo-b"], deleted: [], tokenData: Data([2]))
        batch.append(affected: ["photo-b"], deleted: [], tokenData: Data([3]))

        XCTAssertEqual(batch.affectedIdentifiers, Set(["photo-a", "photo-b"]))
        XCTAssertTrue(batch.deletedIdentifiers.isEmpty)
        XCTAssertEqual(batch.changeCount, 3)
        XCTAssertEqual(batch.tokenData, Data([3]))
        XCTAssertEqual(try batch.serializedTokenData(), Data([3]))
        XCTAssertFalse(batch.shouldFlush)

        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "photo-a", primaryHash: "previous",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100)
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: "photo-a", resourceType: "jpeg",
            filename: "a.jpg", immichId: "remote-a"
        )
        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [
                PhotoAssetSnapshot(localIdentifier: "photo-a", modificationDate: Date(timeIntervalSince1970: 100)),
                PhotoAssetSnapshot(localIdentifier: "photo-b", modificationDate: Date(timeIntervalSince1970: 150))
            ],
            pendingIdentifiers: batch.affectedIdentifiers,
            deletedIdentifiers: batch.deletedIdentifiers,
            tokenData: batch.tokenData!,
            bootstrap: false
        ))
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: "photo-a"))
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: "photo-a"))
        XCTAssertEqual(
            Set(hashRepository.getPendingForegroundPhotoIdentifiers()),
            Set(["photo-a", "photo-b"])
        )
        XCTAssertEqual(hashRepository.loadForegroundPhotoToken(), Data([3]))
    }

    func testForegroundJournalCoalescesRepeatedUpdatesUpToTheBatchLimit() throws {
        var batch = PhotoChangeWindow()
        let updateCount = PhotoChangeWindow.maxChangeBatches - 2
        for i in 0..<updateCount {
            // Metadata/iCloud updates for the same assets should not
            // repeatedly fetch expensive PhotoKit resource metadata.
            batch.append(
                affected: ["photo-\(i % 40)"],
                deleted: [],
                tokenData: Data([UInt8(truncatingIfNeeded: i)])
            )
        }
        XCTAssertFalse(batch.shouldFlush)
        XCTAssertEqual(batch.changeCount, updateCount)
        XCTAssertEqual(batch.affectedIdentifiers.count, 40)
        XCTAssertEqual(batch.tokenData, Data([UInt8(truncatingIfNeeded: updateCount - 1)]))
        // Unrelated deletes stay coalesced. Reinsert after a delete still
        // creates a checkpoint barrier so an old receipt is not reused.
        batch.append(affected: [], deleted: ["unrelated"], tokenData: Data([253]))
        XCTAssertFalse(batch.shouldFlush) // Unrelated deletion no longer triggers a flush.
        XCTAssertTrue(batch.requiresFlushBefore(adding: ["unrelated"]))
        XCTAssertEqual(try batch.serializedTokenData(), Data([253]))
    }

    func testForegroundJournalBatchFlushesEvenWhenOnlyJobEventsOccur() throws {
        var batch = PhotoChangeWindow()
        for i in 0..<PhotoChangeWindow.maxChangeBatches {
            batch.append(affected: [], deleted: [], tokenData: Data([UInt8(truncatingIfNeeded: i)]))
        }
        XCTAssertTrue(batch.shouldFlush)
        XCTAssertTrue(batch.affectedIdentifiers.isEmpty)
        XCTAssertTrue(batch.deletedIdentifiers.isEmpty)
        XCTAssertEqual(batch.changeCount, PhotoChangeWindow.maxChangeBatches)
        XCTAssertEqual(
            try batch.serializedTokenData(),
            Data([UInt8(truncatingIfNeeded: PhotoChangeWindow.maxChangeBatches - 1)])
        )

        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [],
            pendingIdentifiers: batch.affectedIdentifiers,
            deletedIdentifiers: batch.deletedIdentifiers,
            tokenData: batch.tokenData!,
            bootstrap: false
        ))
        XCTAssertEqual(
            hashRepository.loadForegroundPhotoToken(),
            Data([UInt8(truncatingIfNeeded: PhotoChangeWindow.maxChangeBatches - 1)])
        )
        XCTAssertTrue(hashRepository.getPendingForegroundPhotoIdentifiers().isEmpty)
        batch.reset()
        XCTAssertFalse(batch.hasPending)
        XCTAssertNil(try batch.serializedTokenData())
        XCTAssertEqual(batch.changeCount, 0)
    }

    func testForegroundJournalDeletionAndReinsertionCannotReuseOldReceipt() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "same-local-id", primaryHash: "old-hash",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100)
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: "same-local-id", resourceType: "jpeg",
            filename: "old.jpg", immichId: "old-remote"
        )
        var window = PhotoChangeWindow()
        window.append(affected: ["same-local-id"], deleted: [], tokenData: Data([10]))
        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [PhotoAssetSnapshot(
                localIdentifier: "same-local-id", modificationDate: Date(timeIntervalSince1970: 100)
            )],
            pendingIdentifiers: window.affectedIdentifiers,
            deletedIdentifiers: window.deletedIdentifiers,
            tokenData: window.tokenData!, bootstrap: false
        ))
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: "same-local-id"))

        window.reset()
        window.append(affected: [], deleted: ["same-local-id"], tokenData: Data([11]))
        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [], pendingIdentifiers: window.affectedIdentifiers,
            deletedIdentifiers: window.deletedIdentifiers,
            tokenData: window.tokenData!, bootstrap: false
        ))
        XCTAssertFalse(uploadRepository.isAnyResourceUploaded(localIdentifier: "same-local-id"))

        window.reset()
        window.append(affected: ["same-local-id"], deleted: [], tokenData: Data([12]))
        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [PhotoAssetSnapshot(
                localIdentifier: "same-local-id", modificationDate: Date(timeIntervalSince1970: 100)
            )],
            pendingIdentifiers: window.affectedIdentifiers,
            deletedIdentifiers: window.deletedIdentifiers,
            tokenData: window.tokenData!, bootstrap: false
        ))
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: "same-local-id"))
        XCTAssertFalse(uploadRepository.isAnyResourceUploaded(localIdentifier: "same-local-id"))
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), ["same-local-id"])
        XCTAssertEqual(hashRepository.loadForegroundPhotoToken(), Data([12]))
    }

    func testForegroundJournalBatchBoundsUniqueAssetCountAndKeepsDeletionBarrier() {
        var batch = PhotoChangeWindow()
        for i in 0..<PhotoChangeWindow.maxChangedIdentifiers {
            batch.append(affected: ["id-\(i)"], deleted: [], tokenData: Data([2]))
        }
        XCTAssertTrue(batch.shouldFlush)
        XCTAssertEqual(batch.affectedIdentifiers.count, PhotoChangeWindow.maxChangedIdentifiers)

        batch.reset()
        batch.append(affected: ["reinserted"], deleted: [], tokenData: Data([3]))
        // Deletion supersedes the pending update without a separate commit.
        batch.append(affected: [], deleted: ["reinserted"], tokenData: Data([4]))
        XCTAssertTrue(batch.deletedIdentifiers.contains("reinserted"))
        XCTAssertFalse(batch.affectedIdentifiers.contains("reinserted"))
        XCTAssertTrue(batch.requiresFlushBefore(adding: ["reinserted"]))
        XCTAssertFalse(batch.requiresFlushBefore(adding: ["unrelated"]))
    }

    func testForegroundJournalCoalescesUnrelatedDeletesAndStillOrdersReinsertion() throws {
        var batch = PhotoChangeWindow()
        batch.append(affected: ["updated"], deleted: [], tokenData: Data([1]))
        batch.append(affected: [], deleted: ["other"], tokenData: Data([2]))
        XCTAssertEqual(batch.affectedIdentifiers, Set(["updated"]))
        XCTAssertEqual(batch.deletedIdentifiers, Set(["other"]))
        XCTAssertEqual(try batch.serializedTokenData(), Data([2]))
        XCTAssertFalse(batch.shouldFlush)

        // Re-inserting the deleted ID must commit the deletion first.
        XCTAssertTrue(batch.requiresFlushBefore(adding: ["other"]))
        // An empty batch still advances to the latest cursor without work.
        batch.append(affected: [], deleted: [], tokenData: Data([3]))
        XCTAssertEqual(try batch.serializedTokenData(), Data([3]))
    }

    // MARK: - Phase 2: Foreground PhotoKit Change Journal


    func testFirstTimeInventoryBootstrapKeepsLegacyEvidenceAndSeedsOnlyMissing() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "old-uploaded", primaryHash: "existing-sha",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100)
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: "old-uploaded", resourceType: "jpeg",
            filename: "old.jpg", immichId: "on-server"
        )
        XCTAssertTrue(hashRepository.beginLocalPhotoInventoryBootstrap())
        XCTAssertTrue(hashRepository.appendLocalPhotoInventoryBatch([
            (identifier: "old-uploaded", isHidden: false, isBurstFrame: false),
            (identifier: "new-local", isHidden: false, isBurstFrame: false),
            (identifier: "hidden-local", isHidden: true, isBurstFrame: false)
        ]))
        XCTAssertFalse(hashRepository.isLocalPhotoInventoryReady())
        XCTAssertTrue(hashRepository.commitInitialForegroundPhotoBootstrap(tokenData: Data([11])))
        XCTAssertTrue(hashRepository.isLocalPhotoInventoryReady())
        XCTAssertEqual(hashRepository.loadForegroundPhotoToken(), Data([11]))
        XCTAssertEqual(Set(hashRepository.getPendingForegroundPhotoIdentifiers()), ["new-local"])
        XCTAssertEqual(hashRepository.getHashCache(localIdentifier: "old-uploaded")?.sha1Hash, "existing-sha")
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: "old-uploaded"))
        XCTAssertEqual(hashRepository.countNotUploadedVisibleAssets(), 1)
    }


    func testFirstTimeBootstrapEnqueuesReceiptOnlyAssetsForVerification() {
        uploadRepository.recordUploadedAsset(
            localIdentifier: "receipt-only", resourceType: "jpeg",
            filename: "existing.jpg", immichId: "remote-existing"
        )
        XCTAssertTrue(hashRepository.beginLocalPhotoInventoryBootstrap())
        XCTAssertTrue(hashRepository.appendLocalPhotoInventoryBatch([
            (identifier: "receipt-only", isHidden: false, isBurstFrame: false),
            (identifier: "uncached", isHidden: false, isBurstFrame: false),
            (identifier: "hidden-receipt", isHidden: true, isBurstFrame: false)
        ]))
        uploadRepository.recordUploadedAsset(
            localIdentifier: "hidden-receipt", resourceType: "jpeg",
            filename: "hidden.jpg", immichId: "remote-hidden"
        )
        XCTAssertTrue(hashRepository.commitInitialForegroundPhotoBootstrap(tokenData: Data([13])))
        XCTAssertEqual(Set(hashRepository.getPendingForegroundPhotoIdentifiers()),
                       Set(["receipt-only", "uncached"]))
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: "receipt-only"))
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: "hidden-receipt"))
    }

    func testLegacyHiddenAssetIsExcludedFromBackfillInvalidation() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "hidden-legacy", primaryHash: "original",
            rawHash: nil, hasRAW: false, modificationDate: nil
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: "hidden-legacy", resourceType: "jpeg",
            filename: "hidden.jpg", immichId: "remote-hidden"
        )
        XCTAssertTrue(hashRepository.beginLocalPhotoInventoryBootstrap())
        XCTAssertTrue(hashRepository.appendLocalPhotoInventoryBatch([
            (identifier: "hidden-legacy", isHidden: true, isBurstFrame: false)
        ]))
        XCTAssertTrue(hashRepository.finishLocalPhotoInventoryBootstrap())
        XCTAssertFalse(hashRepository.hashCacheRowsNeedingPhotoKitBaseline()
            .contains(where: { $0.localIdentifier == "hidden-legacy" }))
        let backfillResult = hashRepository.backfillPhotoKitVersionMetadata([
            (localIdentifier: "hidden-legacy", sha1Hash: "original",
             modificationDate: Date(timeIntervalSince1970: 200),
             adjustmentVersion: "resource-now")
        ])
        XCTAssertEqual(backfillResult.filled, 0)
        XCTAssertEqual(backfillResult.invalidated, 0)
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: "hidden-legacy"))
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: "hidden-legacy"))
        XCTAssertFalse(hashRepository.getPendingForegroundPhotoIdentifiers().contains("hidden-legacy"))
    }

    func testFirstTimeBootstrapPrunesDeletedLegacyIDsAndQueuesVersionedCaches() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "missing", primaryHash: "deleted-photo",
            rawHash: nil, hasRAW: false, modificationDate: Date(timeIntervalSince1970: 30)
        )
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "edited", primaryHash: "old-sha",
            rawHash: nil, hasRAW: false, modificationDate: Date(timeIntervalSince1970: 40),
            adjustmentVersion: "old-resource"
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: "missing", resourceType: "jpeg",
            filename: "deleted.jpg", immichId: "remote-deleted"
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: "edited", resourceType: "jpeg",
            filename: "edited.jpg", immichId: "remote-edited"
        )
        execute("INSERT INTO background_upload_queue(asset_id, enqueued_at) VALUES ('missing', 1);")
        XCTAssertTrue(hashRepository.beginLocalPhotoInventoryBootstrap())
        XCTAssertTrue(hashRepository.appendLocalPhotoInventoryBatch([(identifier: "edited", isHidden: false, isBurstFrame: false)]))
        XCTAssertTrue(hashRepository.commitInitialForegroundPhotoBootstrap(tokenData: Data([33])))
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: "missing"))
        XCTAssertFalse(uploadRepository.isAnyResourceUploaded(localIdentifier: "missing"))
        XCTAssertEqual(sqlCount("SELECT COUNT(*) FROM background_upload_queue WHERE asset_id = 'missing';"), 0)
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), ["edited"])
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: "edited"))
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: "edited"))
    }

    func testInitialBootstrapLeavesImportedVersionsToBaselineInsteadOfPendingQueue() {
        XCTAssertTrue(hashRepository.batchSaveHashCache(items: [
            (localIdentifier: "imported", sha1Hash: "sha-import",
             fileSize: 0, syncStatus: "checked", adjustmentVersion: "adj:none")
        ]))
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "local", primaryHash: "sha-local",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 40),
            adjustmentVersion: "adj:none"
        )
        XCTAssertTrue(hashRepository.beginLocalPhotoInventoryBootstrap())
        XCTAssertTrue(hashRepository.appendLocalPhotoInventoryBatch([
            (identifier: "imported", isHidden: false, isBurstFrame: false),
            (identifier: "local", isHidden: false, isBurstFrame: false)
        ]))
        XCTAssertTrue(hashRepository.commitInitialForegroundPhotoBootstrap(tokenData: Data([34])))
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), ["local"])
        XCTAssertEqual(
            hashRepository.hashCacheRowsNeedingPhotoKitBaseline().map(\.localIdentifier),
            ["imported"]
        )
    }

    func testBaselineInvalidatesDifferentKnownAdjustmentVersionEvenWithoutDate() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "edited", primaryHash: "sha-before",
            rawHash: nil, hasRAW: false, modificationDate: nil,
            adjustmentVersion: "version-before"
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: "edited", resourceType: "jpeg",
            filename: "edited.jpg", immichId: "remote"
        )
        let backfillResult = hashRepository.backfillPhotoKitVersionMetadata([
            (localIdentifier: "edited", sha1Hash: "sha-before",
             modificationDate: Date(timeIntervalSince1970: 55),
             adjustmentVersion: "version-after")
        ])
        XCTAssertEqual(backfillResult.filled, 0)
        XCTAssertEqual(backfillResult.invalidated, 1)
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: "edited"))
        XCTAssertFalse(uploadRepository.isAnyResourceUploaded(localIdentifier: "edited"))
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), ["edited"])
    }

    func testFirstTimeBootstrapRollbackLeavesNoUsableCursor() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "old-uploaded", primaryHash: "existing-sha",
            rawHash: nil, hasRAW: false, modificationDate: nil
        )
        XCTAssertTrue(hashRepository.beginLocalPhotoInventoryBootstrap())
        XCTAssertTrue(hashRepository.appendLocalPhotoInventoryBatch([
            (identifier: "old-uploaded", isHidden: false, isBurstFrame: false),
            (identifier: "unhashed", isHidden: false, isBurstFrame: false)
        ]))
        execute("""
            CREATE TRIGGER reject_initial_foreground_cursor
            BEFORE INSERT ON foreground_photo_change_state
            BEGIN SELECT RAISE(ABORT, 'forced cursor failure'); END;
            """)
        XCTAssertFalse(hashRepository.commitInitialForegroundPhotoBootstrap(tokenData: Data([12])))
        XCTAssertNil(hashRepository.loadForegroundPhotoToken())
        XCTAssertFalse(hashRepository.isLocalPhotoInventoryReady())
        XCTAssertTrue(hashRepository.getPendingForegroundPhotoIdentifiers().isEmpty)
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: "old-uploaded"))
    }

    func testLegacyBaselineOnlyPromotesMatchingModificationDate() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "unchanged", primaryHash: "old-sha",
            rawHash: nil, hasRAW: false, modificationDate: Date(timeIntervalSince1970: 100)
        )
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "changed", primaryHash: "old-sha-2",
            rawHash: nil, hasRAW: false, modificationDate: Date(timeIntervalSince1970: 100)
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: "unchanged", resourceType: "jpeg",
            filename: "old.jpg", immichId: "remote"
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: "changed", resourceType: "jpeg",
            filename: "new.jpg", immichId: "old-remote"
        )
        let backfillResult = hashRepository.backfillPhotoKitVersionMetadata([
            (localIdentifier: "unchanged", sha1Hash: "old-sha",
             modificationDate: Date(timeIntervalSince1970: 100), adjustmentVersion: "version-v1"),
            (localIdentifier: "changed", sha1Hash: "old-sha-2",
             modificationDate: Date(timeIntervalSince1970: 200), adjustmentVersion: "version-v2")
        ])
        XCTAssertEqual(backfillResult.filled, 1)
        XCTAssertEqual(backfillResult.invalidated, 1)
        XCTAssertEqual(sqlCount("""
            SELECT COUNT(*) FROM hash_cache
            WHERE asset_id = 'unchanged' AND sha1_hash = 'old-sha'
              AND asset_adjustment_version = 'version-v1';
            """), 1)
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: "unchanged"))
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: "changed"))
        XCTAssertFalse(uploadRepository.isAnyResourceUploaded(localIdentifier: "changed"))
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), ["changed"])
    }

    func testFullSnapshotRetainsMatchingLegacyDateWithoutRehash() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "legacy", primaryHash: "old-sha",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100)
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: "legacy", resourceType: "jpeg",
            filename: "old.jpg", immichId: "remote"
        )
        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [PhotoAssetSnapshot(
                localIdentifier: "legacy",
                modificationDate: Date(timeIntervalSince1970: 100),
                adjustmentVersion: "version-v1"
            )],
            pendingIdentifiers: ["legacy"], deletedIdentifiers: [],
            tokenData: Data([10]), bootstrap: true
        ))
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: "legacy"))
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: "legacy"))
        XCTAssertTrue(hashRepository.getPendingForegroundPhotoIdentifiers().isEmpty)
    }

    func testBackgroundExtensionAdoptsMatchingLegacyDate() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "legacy", primaryHash: "old-sha",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100)
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: "legacy", resourceType: "jpeg",
            filename: "old.jpg", immichId: "remote"
        )
        let ext = BackgroundUploadDatabase(testingDatabasePath: databaseURL.path)
        let result = ext.commitChange(
            insertedAssetIds: [], updatedAssetIds: ["legacy"], deletedAssetIds: [],
            updatedAssetModificationDates: ["legacy": Date(timeIntervalSince1970: 100)],
            updatedAssetAdjustmentVersions: ["legacy": "version-v1"],
            tokenData: Data([6])
        )
        XCTAssertEqual(result?.invalidatedVersions, 0)
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: "legacy"))
        XCTAssertEqual(sqlCount("""
            SELECT COUNT(*) FROM hash_cache WHERE asset_id = 'legacy'
            AND asset_adjustment_version = 'version-v1';
            """), 1)
    }

    func testForegroundBootstrapQueuesOnlyUnhashedVisiblePhotos() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "cached", primaryHash: "sha-cached",
            rawHash: nil, hasRAW: false, modificationDate: nil,
            adjustmentVersion: "resource-cached"
        )
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "hidden", primaryHash: "sha-hidden",
            rawHash: nil, hasRAW: false, modificationDate: nil
        )
        execute("INSERT INTO change_tokens(id, token_data, updated_at) VALUES (1, X'ABCD', 0);")
        let snapshots = [
            PhotoAssetSnapshot(
                localIdentifier: "cached",
                modificationDate: nil,
                adjustmentVersion: "resource-cached"
            ),
            PhotoAssetSnapshot(localIdentifier: "new-photo", modificationDate: nil),
            PhotoAssetSnapshot(localIdentifier: "hidden", modificationDate: nil, isHidden: true)
        ]
        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: snapshots,
            pendingIdentifiers: Set(["cached", "new-photo"]),
            deletedIdentifiers: [],
            tokenData: Data([1, 2, 3]),
            bootstrap: true
        ))
        XCTAssertEqual(hashRepository.loadForegroundPhotoToken(), Data([1, 2, 3]))
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), ["new-photo"])
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: "hidden"))
        XCTAssertEqual(hexBlob("SELECT token_data FROM change_tokens WHERE id = 1"), "ABCD")
    }

    func testForegroundDeltaInvalidatesEditsAndDeletesAtomically() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "edited", primaryHash: "sha-old",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100),
            adjustmentVersion: "resource-v1"
        )
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "deleted", primaryHash: "sha-gone",
            rawHash: nil, hasRAW: false, modificationDate: nil
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: "edited", resourceType: "primary", filename: "a.jpg", immichId: "remote-a"
        )
        execute("""
            INSERT INTO foreground_photo_pending_assets(asset_id) VALUES ('old-pending');
            INSERT INTO background_upload_queue(asset_id, enqueued_at) VALUES ('deleted', 1);
            INSERT INTO upload_jobs (asset_id, resource_type, filename, status, created_at, updated_at)
            VALUES ('deleted', 'primary', 'b.jpg', 'pending', 0, 0);
        """)
        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [
                PhotoAssetSnapshot(
                    localIdentifier: "edited",
                    modificationDate: Date(timeIntervalSince1970: 120),
                    adjustmentVersion: "resource-v2"
                ),
                PhotoAssetSnapshot(localIdentifier: "new", modificationDate: nil)
            ],
            pendingIdentifiers: Set(["edited", "new"]),
            deletedIdentifiers: ["deleted"],
            tokenData: Data([5, 6]),
            bootstrap: false
        ))
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: "edited"))
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: "deleted"))
        XCTAssertFalse(uploadRepository.isAnyResourceUploaded(localIdentifier: "edited"))
        XCTAssertEqual(Set(hashRepository.getPendingForegroundPhotoIdentifiers()), ["old-pending", "edited", "new"])
        XCTAssertTrue(queuedIds().isEmpty)
        XCTAssertTrue(jobIds().isEmpty)
        XCTAssertEqual(hashRepository.loadForegroundPhotoToken(), Data([5, 6]))
    }

    func testForegroundMetadataOnlyUpdateKeepsExistingHashAndReceipt() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "favorite-changed", primaryHash: "sha-1",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100),
            adjustmentVersion: "resource-v1"
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: "favorite-changed", resourceType: "primary",
            filename: "a.jpg", immichId: "remote-id"
        )
        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [
                PhotoAssetSnapshot(
                    localIdentifier: "favorite-changed",
                    modificationDate: Date(timeIntervalSince1970: 120),
                    adjustmentVersion: "resource-v1"
                )
            ],
            pendingIdentifiers: ["favorite-changed"],
            deletedIdentifiers: [],
            tokenData: Data([2]),
            bootstrap: false
        ))
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: "favorite-changed"))
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: "favorite-changed"))
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), [])
    }

    func testForegroundMetadataUpdateRetainsHashWhenAdjustmentVersionUnavailable() {
        let id = "icloud-refresh"
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: id,
            primaryHash: "sha-1",
            rawHash: nil,
            hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100),
            adjustmentVersion: "resource-v1"
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: id,
            resourceType: "primary",
            filename: "video.mp4",
            immichId: "remote-id"
        )

        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [PhotoAssetSnapshot(
                localIdentifier: id,
                modificationDate: Date(timeIntervalSince1970: 200),
                adjustmentVersion: nil
            )],
            pendingIdentifiers: [id],
            deletedIdentifiers: [],
            tokenData: Data([10]),
            bootstrap: false
        ))

        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: id))
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: id))
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), [id])
    }

    func testForegroundAdjustmentVersionChangeInvalidatesHash() {
        let id = "resource-edited"
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: id,
            primaryHash: "sha-old",
            rawHash: nil,
            hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100),
            adjustmentVersion: "resource-v1"
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: id,
            resourceType: "primary",
            filename: "photo.jpg",
            immichId: "remote-id"
        )

        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [PhotoAssetSnapshot(
                localIdentifier: id,
                modificationDate: Date(timeIntervalSince1970: 100),
                adjustmentVersion: "resource-v2"
            )],
            pendingIdentifiers: [id],
            deletedIdentifiers: [],
            tokenData: Data([11]),
            bootstrap: false
        ))

        XCTAssertNil(hashRepository.getHashCache(localIdentifier: id))
        XCTAssertFalse(uploadRepository.isAnyResourceUploaded(localIdentifier: id))
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), [id])
    }

    func testPendingFastPathOnlySkipsPhotoKitWhenNoHashOrReceiptExists() {
        XCTAssertTrue(hashRepository.beginLocalPhotoInventoryBootstrap())
        XCTAssertTrue(hashRepository.appendLocalPhotoInventoryBatch([
            (identifier: "plain-visible", isHidden: false, isBurstFrame: false),
            (identifier: "hidden", isHidden: true, isBurstFrame: false),
            (identifier: "hashed", isHidden: false, isBurstFrame: false),
            (identifier: "receipted", isHidden: false, isBurstFrame: false)
        ]))
        XCTAssertTrue(hashRepository.finishLocalPhotoInventoryBootstrap())

        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "hashed", primaryHash: "sha-1",
            rawHash: nil, hasRAW: false, modificationDate: nil,
            adjustmentVersion: "fp-1"
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: "receipted", resourceType: "jpeg",
            filename: "original.jpg", immichId: "server-1"
        )
        execute("""
            INSERT INTO foreground_photo_pending_assets(asset_id) VALUES
            ('plain-visible'), ('hidden'), ('hashed'), ('receipted'), ('unknown');
        """)

        guard let result = hashRepository.classifyForegroundPendingIdentifiers() else {
            return XCTFail("The indexed pending classification must succeed")
        }
        XCTAssertEqual(result.visibleWithoutEvidence, ["plain-visible"])
        XCTAssertEqual(result.hidden, Set(["hidden"]))
        XCTAssertEqual(result.needsPhotoKit, ["hashed", "receipted", "unknown"])
        // Classification must not advance the PhotoKit cursor or remove work.
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers().count, 5)
    }

    func testForegroundPendingWorkSurvivesUntilHashIsPersisted() {
        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [PhotoAssetSnapshot(localIdentifier: "pending", modificationDate: nil)],
            pendingIdentifiers: ["pending"], deletedIdentifiers: [],
            tokenData: Data([9]), bootstrap: false
        ))
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), ["pending"])
        let secondRepository = HashCacheRepository(connection: connection)
        XCTAssertEqual(secondRepository.getPendingForegroundPhotoIdentifiers(), ["pending"])
        secondRepository.saveMultiResourceHashCache(
            localIdentifier: "pending", primaryHash: "sha-done",
            rawHash: nil, hasRAW: false, modificationDate: nil,
            adjustmentVersion: "resource-v1"
        )
        XCTAssertTrue(secondRepository.getPendingForegroundPhotoIdentifiers().isEmpty)
    }

    func testPendingPhotoKitEditRetainsLegacyHashUntilResourceEvidenceExists() {
        let id = "offline-edited"
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: id, primaryHash: "before-edit",
            rawHash: nil, hasRAW: false, modificationDate: nil
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: id, resourceType: "jpeg",
            filename: "original.jpg", immichId: "old-remote"
        )
        let pending = hashRepository.unversionedHashCacheRows()
        XCTAssertTrue(pending.contains { $0.localIdentifier == id })

        // Simulate replaying a persistent edit made while the app was closed.
        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [PhotoAssetSnapshot(
                localIdentifier: id,
                modificationDate: Date(timeIntervalSince1970: 300)
            )],
            pendingIdentifiers: [id], deletedIdentifiers: [],
            tokenData: Data([7]), bootstrap: false
        ))
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: id))
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: id))
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), [id])

        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [PhotoAssetSnapshot(
                localIdentifier: id,
                modificationDate: Date(timeIntervalSince1970: 300),
                adjustmentVersion: "resource-v1"
            )],
            pendingIdentifiers: [id], deletedIdentifiers: [],
            tokenData: Data([8]), bootstrap: false
        ))
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: id))
        XCTAssertFalse(uploadRepository.isAnyResourceUploaded(localIdentifier: id))
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), [id])
    }

    func testImportThenPendingPhotoKitEditInvalidatesImportedChecksumWithResourceEvidence() {
        let id = "imported-while-offline"
        XCTAssertTrue(hashRepository.batchSaveHashCache(items: [
            (localIdentifier: id, sha1Hash: "old-import",
             fileSize: 0, syncStatus: "checked", adjustmentVersion: nil)
        ]))
        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [PhotoAssetSnapshot(
                localIdentifier: id,
                modificationDate: Date(timeIntervalSince1970: 500),
                adjustmentVersion: "resource-v1"
            )],
            pendingIdentifiers: [id], deletedIdentifiers: [],
            tokenData: Data([9]), bootstrap: false
        ))
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: id))
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), [id])
    }

    func testUnversionedHashBackfillPreservesRAWAndServerState() {
        let id = "imported-raw"
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: id, primaryHash: "primary",
            rawHash: "raw", hasRAW: true, modificationDate: nil
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: id, resourceType: "jpeg",
            filename: "a.jpg", immichId: "remote"
        )
        let pending = hashRepository.unversionedHashCacheRows()
        XCTAssertTrue(pending.contains { $0.localIdentifier == id && $0.sha1Hash == "primary" })
        XCTAssertEqual(hashRepository.backfillUnversionedHashDates([
            (localIdentifier: id, sha1Hash: "primary",
             modificationDate: Date(timeIntervalSince1970: 123.5))
        ]), 1)
        XCTAssertEqual(sqlCount("""
            SELECT COUNT(*) FROM hash_cache WHERE asset_id = 'imported-raw'
            AND asset_modification_date = 123.5 AND has_raw = 1 AND raw_hash = 'raw';
            """), 1)
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: id))
        XCTAssertFalse(hashRepository.unversionedHashCacheRows().contains {
            $0.localIdentifier == id
        })
        // Idempotent after the initial baseline.
        XCTAssertEqual(hashRepository.backfillUnversionedHashDates([
            (localIdentifier: id, sha1Hash: "primary",
             modificationDate: Date(timeIntervalSince1970: 999))
        ]), 0)
    }

    func testUnversionedHashBackfillNeverOverwritesConcurrentHash() {
        let id = "concurrent-version"
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: id, primaryHash: "old",
            rawHash: nil, hasRAW: false, modificationDate: nil
        )
        let old = hashRepository.unversionedHashCacheRows()
        XCTAssertTrue(old.contains { $0.localIdentifier == id && $0.sha1Hash == "old" })
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: id, primaryHash: "new",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 400)
        )
        XCTAssertEqual(hashRepository.backfillUnversionedHashDates([
            (localIdentifier: id, sha1Hash: "old",
             modificationDate: Date(timeIntervalSince1970: 100))
        ]), 0)
        XCTAssertEqual(sqlCount("""
            SELECT COUNT(*) FROM hash_cache
            WHERE asset_id = 'concurrent-version' AND sha1_hash = 'new'
              AND asset_modification_date = 400;
            """), 1)
    }

    func testPhotoKitBaselineKeysetPagesRemainStableAfterRowsAreBackfilled() {
        for identifier in ["asset-a", "asset-b", "asset-c", "asset-d", "asset-hidden"] {
            hashRepository.saveMultiResourceHashCache(
                localIdentifier: identifier, primaryHash: "sha-\(identifier)",
                rawHash: nil, hasRAW: false, modificationDate: nil
            )
        }
        XCTAssertTrue(hashRepository.beginLocalPhotoInventoryBootstrap())
        XCTAssertTrue(hashRepository.appendLocalPhotoInventoryBatch([
            (identifier: "asset-hidden", isHidden: true, isBurstFrame: false)
        ]))
        XCTAssertTrue(hashRepository.finishLocalPhotoInventoryBootstrap())

        XCTAssertEqual(hashRepository.countHashCacheRowsNeedingPhotoKitBaseline(), 4)
        let first = hashRepository.hashCacheRowsNeedingPhotoKitBaseline(after: nil, limit: 2)
        XCTAssertEqual(first.map(\.localIdentifier), ["asset-a", "asset-b"])

        let result = hashRepository.backfillPhotoKitVersionMetadata(first.map {
            (
                localIdentifier: $0.localIdentifier,
                sha1Hash: $0.sha1Hash,
                modificationDate: Date(timeIntervalSince1970: 100),
                adjustmentVersion: "resource-\($0.localIdentifier)"
            )
        })
        XCTAssertEqual(result.filled, 2)
        XCTAssertEqual(hashRepository.countHashCacheRowsNeedingPhotoKitBaseline(), 2)

        let second = hashRepository.hashCacheRowsNeedingPhotoKitBaseline(
            after: first.last?.localIdentifier, limit: 2
        )
        XCTAssertEqual(second.map(\.localIdentifier), ["asset-c", "asset-d"])
        XCTAssertTrue(hashRepository.hashCacheRowsNeedingPhotoKitBaseline(
            after: second.last?.localIdentifier, limit: 2
        ).isEmpty)
        XCTAssertTrue(hashRepository.hashCacheRowsNeedingPhotoKitBaseline(after: nil, limit: 0).isEmpty)
    }

    func testPhotoKitBaselineCursorPageUsesIndexedRangeSearch() {
        // Inspect the same SQL constructed by the repository, not a copy of it.
        let sql = "EXPLAIN QUERY PLAN " +
            HashCacheRepository.photoKitBaselinePageSQL(hasCursor: true)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
            sqlite3_finalize(statement)
            return XCTFail("Could not prepare PhotoKit baseline query plan")
        }
        defer { sqlite3_finalize(statement) }

        var hasIndexedRangeSearch = false
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let detail = sqlite3_column_text(statement, 3) else { continue }
            let description = String(cString: detail)
            if description.contains("SEARCH h") && description.contains("asset_id>?") {
                hasIndexedRangeSearch = true
            }
        }
        XCTAssertTrue(hasIndexedRangeSearch, "Cursor pages should seek using the asset ID index")
    }

    func testPhotoKitBaselineBackfillIncludesMissingAdjustmentVersionAndPreservesHashState() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "missing-date-and-version", primaryHash: "primary-a",
            rawHash: "raw-a", hasRAW: true, modificationDate: nil
        )
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "missing-version", primaryHash: "primary-b",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 200)
        )
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "stale-version", primaryHash: "primary-c",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 200)
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: "stale-version",
            resourceType: "jpeg",
            filename: "stale.jpg",
            immichId: "stale-remote"
        )

        let rows = hashRepository.hashCacheRowsNeedingPhotoKitBaseline()
        XCTAssertEqual(
            Set(rows.map(\.localIdentifier)),
            Set(["missing-date-and-version", "missing-version", "stale-version"])
        )

        let backfillResult = hashRepository.backfillPhotoKitVersionMetadata([
            (
                localIdentifier: "missing-date-and-version",
                sha1Hash: "primary-a",
                modificationDate: Date(timeIntervalSince1970: 100),
                adjustmentVersion: "resource-a"
            ),
            (
                localIdentifier: "missing-version",
                sha1Hash: "primary-b",
                modificationDate: Date(timeIntervalSince1970: 200),
                adjustmentVersion: "resource-b"
            ),
            (
                localIdentifier: "stale-version",
                sha1Hash: "primary-c",
                modificationDate: Date(timeIntervalSince1970: 300),
                adjustmentVersion: "resource-c"
            )
        ])
        XCTAssertEqual(backfillResult.filled, 2)
        XCTAssertEqual(backfillResult.invalidated, 1)

        XCTAssertEqual(sqlCount("""
            SELECT COUNT(*) FROM hash_cache
            WHERE asset_id = 'missing-date-and-version'
              AND asset_modification_date = 100
              AND asset_adjustment_version = 'resource-a'
              AND raw_hash = 'raw-a' AND has_raw = 1;
            """), 1)
        XCTAssertEqual(sqlCount("""
            SELECT COUNT(*) FROM hash_cache
            WHERE asset_id = 'missing-version'
              AND asset_modification_date = 200
              AND asset_adjustment_version = 'resource-b';
            """), 1)
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: "stale-version"))
        XCTAssertFalse(uploadRepository.isAnyResourceUploaded(localIdentifier: "stale-version"))
        XCTAssertEqual(sqlCount("""
            SELECT COUNT(*) FROM foreground_photo_pending_assets
            WHERE asset_id = 'stale-version';
            """), 1)
        XCTAssertTrue(hashRepository.hashCacheRowsNeedingPhotoKitBaseline().isEmpty)
    }

    func testImmichImportDoesNotOverwriteVersionedRAWCacheOrReceipts() {
        let id = "existing-pair"
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: id, primaryHash: "existing-primary",
            rawHash: "existing-raw", hasRAW: true,
            modificationDate: Date(timeIntervalSince1970: 123)
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: id, resourceType: "jpeg",
            filename: "image.jpg", immichId: "existing-remote"
        )
        hashRepository.batchSaveHashCache(items: [
            (localIdentifier: id, sha1Hash: "different-import", fileSize: 0, syncStatus: "checked", adjustmentVersion: nil),
            (localIdentifier: "imported-new", sha1Hash: "imported-hash", fileSize: 0, syncStatus: "checked", adjustmentVersion: nil)
        ])

        XCTAssertEqual(hashRepository.getHashCache(localIdentifier: id)?.sha1Hash, "existing-primary")
        XCTAssertEqual(sqlCount("""
            SELECT COUNT(*) FROM hash_cache WHERE asset_id = 'existing-pair'
              AND raw_hash = 'existing-raw' AND has_raw = 1
              AND asset_modification_date = 123 AND is_on_server = 0;
            """), 1)
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: id))
        XCTAssertEqual(hashRepository.getHashCache(localIdentifier: "imported-new")?.sha1Hash, "imported-hash")
        XCTAssertEqual(sqlCount("""
            SELECT COUNT(*) FROM hash_cache WHERE asset_id = 'imported-new'
              AND asset_modification_date IS NULL AND is_on_server = 1;
            """), 1)
    }

    func testImmichReimportMatchingHashPreservesVersionAndMarksOnServer() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "matching", primaryHash: "matching-hash",
            rawHash: "raw-hash", hasRAW: true,
            modificationDate: Date(timeIntervalSince1970: 150)
        )
        hashRepository.batchSaveHashCache(items: [
            (localIdentifier: "matching", sha1Hash: "matching-hash", fileSize: 0, syncStatus: "checked", adjustmentVersion: nil)
        ])
        XCTAssertEqual(sqlCount("""
            SELECT COUNT(*) FROM hash_cache WHERE asset_id = 'matching'
              AND sha1_hash = 'matching-hash' AND raw_hash = 'raw-hash'
              AND has_raw = 1 AND asset_modification_date = 150 AND is_on_server = 1;
            """), 1)
        // The imported primary exists remotely, but its RAW companion still
        // needs checking and must not be stranded after checked_at is set.
        XCTAssertTrue(queuedIds().contains("matching"))
    }

    func testImportRollsBackServerStatusIfRAWQueueInsertFails() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "incomplete-raw", primaryHash: "primary",
            rawHash: "raw", hasRAW: true,
            modificationDate: Date(timeIntervalSince1970: 250)
        )
        execute("""
            CREATE TRIGGER reject_import_queue
            BEFORE INSERT ON background_upload_queue
            BEGIN SELECT RAISE(ABORT, 'queue write failed'); END;
        """)
        XCTAssertFalse(hashRepository.batchSaveHashCache(items: [
            (localIdentifier: "incomplete-raw", sha1Hash: "primary",
             fileSize: 0, syncStatus: "checked", adjustmentVersion: nil)
        ]))
        XCTAssertEqual(sqlCount("""
            SELECT COUNT(*) FROM hash_cache
            WHERE asset_id = 'incomplete-raw' AND is_on_server = 0
              AND checked_at IS NULL AND raw_hash = 'raw'
              AND asset_modification_date = 250;
            """), 1)
        XCTAssertFalse(queuedIds().contains("incomplete-raw"))
    }

    func testImportedHashesSurvivePhotoKitBaselineWithoutRequeue() {
        XCTAssertTrue(hashRepository.batchSaveHashCache(items: [
            (localIdentifier: "imported-1", sha1Hash: "sha-1",
             fileSize: 0, syncStatus: "checked", adjustmentVersion: nil),
            (localIdentifier: "imported-2", sha1Hash: "sha-2",
             fileSize: 0, syncStatus: "pending", adjustmentVersion: nil)
        ]))
        let rows = hashRepository.hashCacheRowsNeedingPhotoKitBaseline()
        XCTAssertEqual(
            Set(rows.map(\.localIdentifier)), ["imported-1", "imported-2"]
        )
        let backfillResult = hashRepository.backfillPhotoKitVersionMetadata([
            (localIdentifier: "imported-1", sha1Hash: "sha-1",
             modificationDate: Date(timeIntervalSince1970: 500),
             adjustmentVersion: "resource-1"),
            (localIdentifier: "imported-2", sha1Hash: "sha-2",
             modificationDate: Date(timeIntervalSince1970: 600),
             adjustmentVersion: "resource-2")
        ])
        XCTAssertEqual(backfillResult.filled, 2)
        XCTAssertEqual(backfillResult.invalidated, 0)
        // The baseline must stamp, never wipe: deleting imported checksums
        // re-queued the entire imported library for a full rehash on launch.
        XCTAssertEqual(
            hashRepository.getHashCache(localIdentifier: "imported-1")?.sha1Hash, "sha-1"
        )
        XCTAssertEqual(
            hashRepository.getHashCache(localIdentifier: "imported-2")?.sha1Hash, "sha-2"
        )
        XCTAssertTrue(hashRepository.getPendingForegroundPhotoIdentifiers().isEmpty)
        XCTAssertTrue(hashRepository.hashCacheRowsNeedingPhotoKitBaseline().isEmpty)
        XCTAssertEqual(sqlCount("""
            SELECT COUNT(*) FROM hash_cache
            WHERE asset_id = 'imported-1' AND sha1_hash = 'sha-1'
              AND asset_modification_date = 500
              AND asset_adjustment_version = 'resource-1'
              AND is_on_server = 1;
            """), 1)
    }

    func testImportPersistsImmichAdjustmentVersionWithoutOverwritingExistingHash() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "existing", primaryHash: "sha-local",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100),
            adjustmentVersion: "adj:none"
        )
        XCTAssertTrue(hashRepository.batchSaveHashCache(items: [
            (localIdentifier: "imported", sha1Hash: "sha-import",
             fileSize: 0, syncStatus: "pending", adjustmentVersion: "adj:200"),
            (localIdentifier: "existing", sha1Hash: "sha-import",
             fileSize: 0, syncStatus: "pending", adjustmentVersion: "adj:300")
        ]))
        XCTAssertEqual(sqlCount("""
            SELECT COUNT(*) FROM hash_cache
            WHERE asset_id = 'imported' AND asset_adjustment_version = 'adj:200'
              AND asset_modification_date IS NULL;
            """), 1)
        XCTAssertEqual(sqlCount("""
            SELECT COUNT(*) FROM hash_cache
            WHERE asset_id = 'existing' AND sha1_hash = 'sha-local'
              AND asset_adjustment_version = 'adj:none';
            """), 1)
    }

    func testImportedMatchingAdjustmentVersionSurvivesBaseline() {
        XCTAssertTrue(hashRepository.batchSaveHashCache(items: [
            (localIdentifier: "imported", sha1Hash: "sha-import",
             fileSize: 0, syncStatus: "checked", adjustmentVersion: "adj:none")
        ]))
        let result = hashRepository.backfillPhotoKitVersionMetadata([
            (localIdentifier: "imported", sha1Hash: "sha-import",
             modificationDate: Date(timeIntervalSince1970: 500),
             adjustmentVersion: "adj:none")
        ])
        XCTAssertEqual(result.filled, 1)
        XCTAssertEqual(result.invalidated, 0)
        XCTAssertEqual(sqlCount("""
            SELECT COUNT(*) FROM hash_cache
            WHERE asset_id = 'imported' AND sha1_hash = 'sha-import'
              AND asset_modification_date = 500
              AND asset_adjustment_version = 'adj:none';
            """), 1)
        XCTAssertTrue(hashRepository.getPendingForegroundPhotoIdentifiers().isEmpty)
    }

    func testImportedAdjustmentVersionEditedAfterImmichSyncInvalidatesOnBaseline() {
        XCTAssertTrue(hashRepository.batchSaveHashCache(items: [
            (localIdentifier: "edited", sha1Hash: "sha-before-edit",
             fileSize: 0, syncStatus: "checked", adjustmentVersion: "adj:none")
        ]))
        let result = hashRepository.backfillPhotoKitVersionMetadata([
            (localIdentifier: "edited", sha1Hash: "sha-before-edit",
             modificationDate: Date(timeIntervalSince1970: 500),
             adjustmentVersion: "adj:450")
        ])
        XCTAssertEqual(result.filled, 0)
        XCTAssertEqual(result.invalidated, 1)
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: "edited"))
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), ["edited"])
    }

    func testFullSnapshotInvalidatesImportedAdjustmentVersionEditedAfterImmichSync() {
        XCTAssertTrue(hashRepository.batchSaveHashCache(items: [
            (localIdentifier: "edited", sha1Hash: "sha-before-edit",
             fileSize: 0, syncStatus: "pending", adjustmentVersion: "adj:none")
        ]))
        hashRepository.resetCacheForModifiedAssets(
            snapshots: [PhotoAssetSnapshot(
                localIdentifier: "edited",
                modificationDate: Date(timeIntervalSince1970: 300),
                adjustmentVersion: "adj:250"
            )],
            pruneOrphans: true
        )
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: "edited"))
    }

    func testImporterReadsImmichAdjustmentTimeAsAdjustmentVersion() throws {
        let fixture = try makeImmichFixture(includeAdjustmentTime: true)
        defer { fixture.close() }
        fixture.exec("""
            INSERT INTO remote_asset_entity (checksum) VALUES ('AAEC');
            INSERT INTO local_asset_entity (id, name, type, checksum, width, height, is_favorite, adjustment_time) VALUES
                ('edited', 'a.jpg', 1, 'AAEC', 1, 1, 0, '2024-05-01T12:34:56.000Z'),
                ('unedited', 'b.jpg', 1, 'AAED', 1, 1, 0, NULL),
                ('unparseable', 'c.jpg', 1, 'AAEE', 1, 1, 0, 'garbage'),
                ('unhashed', 'd.jpg', 1, NULL, 1, 1, 0, NULL);
            """)
        let result = try XCTUnwrap(ImmichSQLiteImporter.readLocalHashes(db: fixture.db, remoteChecksums: ["AAEC"]))
        let byId = Dictionary(uniqueKeysWithValues: result.rows.map { ($0.localIdentifier, $0) })
        XCTAssertEqual(Set(byId.keys), ["edited", "unedited", "unparseable"])
        XCTAssertEqual(byId["edited"]?.adjustmentVersion, "adj:1714566896")
        XCTAssertEqual(byId["edited"]?.sha1Hash, "000102")
        XCTAssertEqual(byId["edited"]?.isOnServer, true)
        XCTAssertEqual(byId["unedited"]?.adjustmentVersion, "adj:none")
        XCTAssertEqual(byId["unedited"]?.isOnServer, false)
        XCTAssertNil(byId["unparseable"]?.adjustmentVersion)
    }

    func testImporterLeavesAdjustmentVersionUnknownForImmichDatabaseWithoutColumn() throws {
        let fixture = try makeImmichFixture(includeAdjustmentTime: false)
        defer { fixture.close() }
        fixture.exec("""
            INSERT INTO local_asset_entity (id, name, type, checksum, width, height, is_favorite) VALUES
                ('legacy', 'a.jpg', 1, 'AAEC', 1, 1, 0);
            """)
        let result = try XCTUnwrap(ImmichSQLiteImporter.readLocalHashes(db: fixture.db, remoteChecksums: []))
        XCTAssertEqual(result.rows.map(\.localIdentifier), ["legacy"])
        XCTAssertNil(result.rows.first?.adjustmentVersion)
    }

    func testExtensionMigratesDatabaseBeforeHostAppRuns() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("extension-first-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        let legacy = try XCTUnwrap(raw)
        XCTAssertEqual(sqlite3_exec(legacy, """
            CREATE TABLE local_photo_assets (asset_id TEXT PRIMARY KEY NOT NULL, is_hidden INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE local_photo_inventory_state (id INTEGER PRIMARY KEY CHECK (id = 1), is_ready INTEGER NOT NULL DEFAULT 0);
            INSERT INTO local_photo_inventory_state(id, is_ready) VALUES (1, 1);
            PRAGMA user_version = 16;
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(legacy)

        // Only the extension opens the database after an app update.
        _ = BackgroundUploadDatabase(testingDatabasePath: url.path)

        XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        let db = try XCTUnwrap(raw)
        defer { sqlite3_close(db) }
        func int(_ sql: String) -> Int32? {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return sqlite3_column_int(statement, 0)
        }
        XCTAssertEqual(int("PRAGMA user_version;"), Int32(DatabaseSchema.version))
        XCTAssertEqual(int("SELECT COUNT(*) FROM pragma_table_info('local_photo_assets') WHERE name = 'is_burst_frame';"), 1)
        XCTAssertEqual(int("SELECT is_ready FROM local_photo_inventory_state WHERE id = 1;"), 0)
        XCTAssertNotNil(int("SELECT COUNT(*) FROM upload_jobs;"))
    }

    func testUpgradeRechecksServerFlagsThatNothingExplains() async {
        XCTAssertTrue(repository.saveServerAssets([
            ServerAssetRecord(immichId: "plain", checksum: "plain-hash"),
            ServerAssetRecord(immichId: "rewritten", checksum: "server-hash", sourceChecksum: "source-hash"),
        ]))
        execute("""
            INSERT INTO hash_cache
              (asset_id, sha1_hash, calculated_at, checked_at, is_on_server, raw_hash, has_raw, raw_on_server)
            VALUES ('deleted', 'deleted-hash', 0, 1, 1, NULL, 0, 0),
                   ('raw-deleted', 'plain-hash', 0, 1, 1, 'deleted-raw-hash', 1, 1),
                   ('matches-checksum', 'plain-hash', 0, 1, 1, NULL, 0, 0),
                   ('matches-source', 'source-hash', 0, 1, 1, NULL, 0, 0),
                   ('has-receipt', 'unmatched-hash', 0, 1, 1, NULL, 0, 0),
                   ('not-uploaded', 'other-hash', 0, 1, 0, NULL, 0, 0);
            INSERT INTO uploaded_assets (asset_id, resource_type, filename, immich_id, uploaded_at)
            VALUES ('has-receipt', 'jpeg', 'image.jpg', 'remote', 0);
            PRAGMA user_version = 17;
            """)

        SQLiteConnection.testing(databasePath: databaseURL.path).ensureInitialized()

        let unchecked = await uncheckedHashIds()
        XCTAssertEqual(Set(unchecked), ["deleted", "raw-deleted"])
    }

    func testReleasedV8DatabaseMigratesToAdjustmentVersionColumns() {
        execute("ALTER TABLE hash_cache DROP COLUMN asset_adjustment_version;")
        execute("ALTER TABLE uploaded_assets DROP COLUMN asset_adjustment_version;")
        execute("PRAGMA user_version = 8;")
        let migrated = SQLiteConnection.testing(databasePath: databaseURL.path)
        migrated.ensureInitialized()
        func columns(_ table: String) -> Set<String> {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(migrated.db, "PRAGMA table_info(\(table));", -1, &statement, nil) == SQLITE_OK else {
                return []
            }
            var names = Set<String>()
            while sqlite3_step(statement) == SQLITE_ROW {
                if let name = sqlite3_column_text(statement, 1) { names.insert(String(cString: name)) }
            }
            return names
        }
        XCTAssertTrue(columns("hash_cache").contains("asset_adjustment_version"))
        XCTAssertTrue(columns("uploaded_assets").contains("asset_adjustment_version"))
        XCTAssertFalse(columns("hash_cache").contains("asset_resource_fingerprint"))
        XCTAssertFalse(columns("uploaded_assets").contains("asset_resource_fingerprint"))
    }

    private struct ImmichFixture {
        let db: OpaquePointer
        let url: URL

        func exec(_ sql: String) {
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        }

        func close() {
            sqlite3_close(db)
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func makeImmichFixture(includeAdjustmentTime: Bool) throws -> ImmichFixture {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("immich-fixture-\(UUID().uuidString).sqlite")
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
            throw XCTSkip("Could not create Immich fixture database")
        }
        let fixture = ImmichFixture(db: db, url: url)
        fixture.exec("""
            CREATE TABLE remote_asset_entity (checksum TEXT);
            CREATE TABLE local_asset_entity (
                id TEXT PRIMARY KEY, name TEXT, type INTEGER, checksum TEXT,
                width INTEGER, height INTEGER, is_favorite INTEGER
                \(includeAdjustmentTime ? ", adjustment_time TEXT" : "")
            );
            """)
        return fixture
    }

    func testFullSnapshotStampsImportedRowWithoutEvidence() {
        XCTAssertTrue(hashRepository.batchSaveHashCache(items: [
            (localIdentifier: "imported", sha1Hash: "sha-import",
             fileSize: 0, syncStatus: "pending", adjustmentVersion: nil)
        ]))
        hashRepository.resetCacheForModifiedAssets(
            snapshots: [PhotoAssetSnapshot(
                localIdentifier: "imported",
                modificationDate: Date(timeIntervalSince1970: 300),
                adjustmentVersion: "resource-now"
            )],
            pruneOrphans: true
        )
        XCTAssertEqual(sqlCount("""
            SELECT COUNT(*) FROM hash_cache
            WHERE asset_id = 'imported' AND sha1_hash = 'sha-import'
              AND asset_modification_date = 300
              AND asset_adjustment_version = 'resource-now';
            """), 1)
    }

    func testUploadVersionHeaderRetainsSubsecondPrecisionAndRejectsLegacyJobs() {
        let recorded = Date(timeIntervalSince1970: 1_791_297_704.25)
        let same = Date(timeIntervalSince1970: 1_791_297_704.25)
        let edited = Date(timeIntervalSince1970: 1_791_297_704.75)
        let header = PhotoAssetVersionPolicy.uploadVersionHeader(for: recorded)

        XCTAssertNotNil(header)
        XCTAssertTrue(PhotoAssetVersionPolicy.matchesUploadVersion(header, currentDate: same))
        XCTAssertFalse(PhotoAssetVersionPolicy.matchesUploadVersion(header, currentDate: edited))
        XCTAssertFalse(PhotoAssetVersionPolicy.matchesUploadVersion(header, currentDate: nil))
        XCTAssertFalse(PhotoAssetVersionPolicy.matchesUploadVersion(nil, currentDate: same))
        XCTAssertFalse(PhotoAssetVersionPolicy.matchesUploadVersion("not-a-version", currentDate: same))
        XCTAssertEqual(PhotoAssetVersionPolicy.uploadVersionHeader(for: nil), "unknown")
        XCTAssertTrue(PhotoAssetVersionPolicy.matchesUploadVersion("unknown", currentDate: nil))
        XCTAssertFalse(PhotoAssetVersionPolicy.matchesUploadVersion("unknown", currentDate: same))
        XCTAssertFalse(PhotoAssetVersionPolicy.matchesUploadVersion(header, currentDate: nil))
    }

    func testBatchedUploadCachePresenceAcrossSQLiteParameterChunks() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "asset-0", primaryHash: "first",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100)
        )
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "asset-401", primaryHash: "second",
            rawHash: "raw", hasRAW: true,
            modificationDate: Date(timeIntervalSince1970: 200)
        )
        let selected = (0..<450).map { "asset-\($0)" }
        XCTAssertEqual(
            hashRepository.cachedHashIdentifiers(for: selected),
            Set(["asset-0", "asset-401"])
        )
        XCTAssertEqual(hashRepository.cachedHashIdentifiers(for: []), Set<String>())
    }

    func testForegroundBootstrapRetainsLegacyHashUntilResourceEvidenceExists() {
        let id = "legacy"
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: id, primaryHash: "sha-legacy",
            rawHash: nil, hasRAW: false, modificationDate: nil
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: id, resourceType: "jpeg",
            filename: "image.jpg", immichId: "existing-remote"
        )
        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [PhotoAssetSnapshot(
                localIdentifier: id, modificationDate: Date(timeIntervalSince1970: 100)
            )],
            pendingIdentifiers: [id], deletedIdentifiers: [],
            tokenData: Data([1]), bootstrap: true
        ))
        XCTAssertEqual(sqlCount("""
            SELECT COUNT(*) FROM hash_cache
            WHERE asset_id = 'legacy' AND asset_modification_date IS NULL;
            """), 1)
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: id))
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), [id])

        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [PhotoAssetSnapshot(
                localIdentifier: id,
                modificationDate: Date(timeIntervalSince1970: 100),
                adjustmentVersion: "resource-v1"
            )],
            pendingIdentifiers: [id], deletedIdentifiers: [],
            tokenData: Data([2]), bootstrap: false
        ))
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: id))
        XCTAssertFalse(uploadRepository.isAnyResourceUploaded(localIdentifier: id))
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), [id])
    }

    func testFallbackSnapshotRetainsUnknownVisibleVersion() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "fallback-legacy", primaryHash: "cached",
            rawHash: nil, hasRAW: false, modificationDate: nil
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: "fallback-legacy", resourceType: "jpeg",
            filename: "photo.jpg", immichId: "remote"
        )
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "hidden-legacy", primaryHash: "hidden",
            rawHash: nil, hasRAW: false, modificationDate: nil
        )
        hashRepository.resetCacheForModifiedAssets(
            snapshots: [
                PhotoAssetSnapshot(localIdentifier: "fallback-legacy",
                                   modificationDate: Date(timeIntervalSince1970: 200)),
                PhotoAssetSnapshot(localIdentifier: "hidden-legacy",
                                   modificationDate: nil, isHidden: true)
            ]
        )
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: "fallback-legacy"))
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: "fallback-legacy"))
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: "hidden-legacy"))
    }

    func testUnknownModificationDateDoesNotInvalidateWithoutResourceEvidence() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "legacy", primaryHash: "sha-legacy",
            rawHash: nil, hasRAW: false, modificationDate: nil
        )
        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [
                PhotoAssetSnapshot(
                    localIdentifier: "legacy", modificationDate: Date(timeIntervalSince1970: 120)
                )
            ],
            pendingIdentifiers: ["legacy"], deletedIdentifiers: [],
            tokenData: Data([1]), bootstrap: false
        ))
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: "legacy"))
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), ["legacy"])
    }

    func testBootstrapKeepsPendingAssetWhenAdjustmentVersionIsUnavailable() {
        let id = "bootstrap-resource-unavailable"
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: id, primaryHash: "sha-legacy",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100),
            adjustmentVersion: "resource-v1"
        )
        execute("INSERT INTO foreground_photo_pending_assets(asset_id) VALUES ('bootstrap-resource-unavailable');")

        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [PhotoAssetSnapshot(
                localIdentifier: id,
                modificationDate: Date(timeIntervalSince1970: 120),
                adjustmentVersion: nil
            )],
            pendingIdentifiers: [id], deletedIdentifiers: [],
            tokenData: Data([8]), bootstrap: true
        ))

        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), [id])
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: id))
    }

    func testForegroundDeltaFailureRollsBackCheckpointAndHashInvalidation() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "edited", primaryHash: "sha-before",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100)
        )
        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [], pendingIdentifiers: [], deletedIdentifiers: [],
            tokenData: Data([1]), bootstrap: false
        ))
        execute("""
            CREATE TRIGGER block_pending_ingestion
            BEFORE INSERT ON foreground_photo_pending_assets
            BEGIN SELECT RAISE(ABORT, 'simulate interrupted delta'); END;
        """)
        XCTAssertFalse(hashRepository.applyForegroundPhotoChanges(
            snapshots: [PhotoAssetSnapshot(
                localIdentifier: "edited", modificationDate: Date(timeIntervalSince1970: 120)
            )],
            pendingIdentifiers: ["edited"], deletedIdentifiers: [],
            tokenData: Data([2]), bootstrap: false
        ))
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: "edited"))
        XCTAssertEqual(hashRepository.loadForegroundPhotoToken(), Data([1]))
    }

    func testBootstrapPrunesDeletedQueueOnlyButPreservesHiddenCache() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "hidden", primaryHash: "sha-hidden",
            rawHash: nil, hasRAW: false, modificationDate: nil
        )
        execute("""
            INSERT INTO background_upload_queue(asset_id, enqueued_at)
            VALUES ('deleted-queue-only', 1), ('hidden', 2);
        """)
        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [
                PhotoAssetSnapshot(localIdentifier: "hidden", modificationDate: nil, isHidden: true)
            ],
            pendingIdentifiers: [], deletedIdentifiers: [],
            tokenData: Data([0]), bootstrap: true
        ))
        XCTAssertEqual(queuedIds(), ["hidden"])
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: "hidden"))
        XCTAssertTrue(hashRepository.getPendingForegroundPhotoIdentifiers().isEmpty)
    }

    func testBackgroundPhotoKitMetadataUpdateRetainsKnownHashAndUploadReceipts() {
        let id = "unchanged-raw-pair"
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: id, primaryHash: "sha-jpeg", rawHash: "sha-raw",
            hasRAW: true, modificationDate: Date(timeIntervalSince1970: 100),
            adjustmentVersion: "resource-v1"
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: id, resourceType: "jpeg", filename: "image.jpg", immichId: "remote-jpeg"
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: id, resourceType: "raw", filename: "image.dng", immichId: "remote-raw"
        )
        execute("""
            INSERT INTO upload_jobs (asset_id, resource_type, filename, status, created_at, updated_at)
            VALUES ('unchanged-raw-pair', 'jpeg', 'image.jpg', 'completed', 0, 0),
                   ('unchanged-raw-pair', 'raw', 'image.dng', 'completed', 0, 0);
        """)

        let background = BackgroundUploadDatabase(testingDatabasePath: databaseURL.path)
        let summary = background.commitChange(
            insertedAssetIds: [], updatedAssetIds: [id], deletedAssetIds: [],
            updatedAssetModificationDates: [id: Date(timeIntervalSince1970: 100)],
            updatedAssetAdjustmentVersions: [id: "resource-v1"],
            tokenData: Data([1])
        )

        XCTAssertEqual(summary?.retainedVersions, 1)
        XCTAssertEqual(summary?.invalidatedVersions, 0)
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: id))
        XCTAssertEqual(sqlCount("SELECT COUNT(*) FROM hash_cache WHERE raw_hash = 'sha-raw';"), 1)
        XCTAssertEqual(sqlCount("SELECT COUNT(*) FROM uploaded_assets WHERE asset_id = 'unchanged-raw-pair';"), 2)
        XCTAssertEqual(sqlCount("SELECT COUNT(*) FROM upload_jobs WHERE asset_id = 'unchanged-raw-pair';"), 2)
        XCTAssertEqual(background.loadChangeToken(), Data([1]))
        XCTAssertTrue(queuedIds().contains(id))
        XCTAssertEqual(summary?.foregroundCandidatesQueued, 0)
        XCTAssertEqual(summary?.foregroundVerifiedSkipped, 1)
        XCTAssertTrue(hashRepository.getPendingForegroundPhotoIdentifiers().isEmpty)
    }

    func testBackgroundMetadataUpdatesSkipRedundantForegroundVerification() {
        let ids = (0..<80).map { "metadata-only-\($0)" }
        for id in ids {
            hashRepository.saveMultiResourceHashCache(
                localIdentifier: id, primaryHash: "sha-\(id)",
                rawHash: nil, hasRAW: false,
                modificationDate: Date(timeIntervalSince1970: 100),
                adjustmentVersion: "stable-resource"
            )
        }
        let versions = Dictionary(uniqueKeysWithValues: ids.map { ($0, "stable-resource") })
        let dates = Dictionary(uniqueKeysWithValues: ids.map {
            ($0, Date(timeIntervalSince1970: 120))
        })
        let background = BackgroundUploadDatabase(testingDatabasePath: databaseURL.path)
        let summary = background.commitChange(
            insertedAssetIds: [], updatedAssetIds: Set(ids), deletedAssetIds: [],
            updatedAssetModificationDates: dates,
            updatedAssetAdjustmentVersions: versions,
            tokenData: Data([24])
        )
        XCTAssertEqual(summary?.foregroundCandidatesQueued, 0)
        XCTAssertEqual(summary?.foregroundVerifiedSkipped, 80)
        XCTAssertTrue(hashRepository.getPendingForegroundPhotoIdentifiers().isEmpty)
        XCTAssertEqual(sqlCount("SELECT COUNT(*) FROM hash_cache;"), 80)
        XCTAssertEqual(background.loadChangeToken(), Data([24]))
    }

    func testBackgroundMetadataUpdateDoesNotDropAlreadyPendingForegroundWork() {
        let id = "foreground-newer-pending"
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: id, primaryHash: "sha-current",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100),
            adjustmentVersion: "stable-resource"
        )
        execute("INSERT INTO foreground_photo_pending_assets(asset_id) VALUES ('foreground-newer-pending');")
        let background = BackgroundUploadDatabase(testingDatabasePath: databaseURL.path)
        let summary = background.commitChange(
            insertedAssetIds: [], updatedAssetIds: [id], deletedAssetIds: [],
            updatedAssetModificationDates: [id: Date(timeIntervalSince1970: 120)],
            updatedAssetAdjustmentVersions: [id: "stable-resource"],
            tokenData: Data([25])
        )
        XCTAssertEqual(summary?.foregroundCandidatesQueued, 0)
        XCTAssertEqual(summary?.foregroundVerifiedSkipped, 1)
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), [id])
    }

    func testBackgroundInvalidatesVersionChangedWithinOneSecond() {
        let id = "adjacent-version"
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: id, primaryHash: "sha-old",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100),
            adjustmentVersion: "resource-v1"
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: id, resourceType: "jpeg",
            filename: "a.jpg", immichId: "remote-id"
        )
        let background = BackgroundUploadDatabase(testingDatabasePath: databaseURL.path)
        let summary = background.commitChange(
            insertedAssetIds: [], updatedAssetIds: [id], deletedAssetIds: [],
            updatedAssetModificationDates: [id: Date(timeIntervalSince1970: 100.5)],
            updatedAssetAdjustmentVersions: [id: "resource-v2"],
            tokenData: Data([3])
        )

        XCTAssertEqual(summary?.retainedVersions, 0)
        XCTAssertEqual(summary?.invalidatedVersions, 1)
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: id))
        XCTAssertFalse(uploadRepository.isAnyResourceUploaded(localIdentifier: id))
        XCTAssertEqual(background.loadChangeToken(), Data([3]))
        XCTAssertEqual(summary?.foregroundCandidatesQueued, 1)
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), [id])
    }

    func testForegroundInvalidatesAdjustmentVersionChangeWithSubSecondModificationDate() {
        let id = "short-edit"
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: id, primaryHash: "sha-old",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100),
            adjustmentVersion: "resource-v1"
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: id, resourceType: "jpeg",
            filename: "a.jpg", immichId: "remote-id"
        )

        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [PhotoAssetSnapshot(
                localIdentifier: id,
                modificationDate: Date(timeIntervalSince1970: 100.5),
                adjustmentVersion: "resource-v2"
            )],
            pendingIdentifiers: [id],
            deletedIdentifiers: [],
            tokenData: Data([5]),
            bootstrap: false
        ))
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: id))
        XCTAssertFalse(uploadRepository.isAnyResourceUploaded(localIdentifier: id))
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), [id])
    }

    func testForegroundBootstrapInvalidatesAdjustmentVersionChange() {
        let id = "bootstrap-edit"
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: id, primaryHash: "sha-old",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100),
            adjustmentVersion: "resource-v1"
        )
        XCTAssertTrue(hashRepository.applyForegroundPhotoChanges(
            snapshots: [PhotoAssetSnapshot(
                localIdentifier: id,
                modificationDate: Date(timeIntervalSince1970: 100.5),
                adjustmentVersion: "resource-v2"
            )],
            pendingIdentifiers: [id],
            deletedIdentifiers: [],
            tokenData: Data([6]),
            bootstrap: true
        ))
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: id))
        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), [id])
    }

    func testBackgroundPhotoKitInvalidatesOnlyAdjustmentVersionChanges() {
        let ids = ["edited", "legacy", "missing-date", "receipt-only"]
        for id in ids {
            if id != "receipt-only" {
                hashRepository.saveMultiResourceHashCache(
                    localIdentifier: id, primaryHash: "sha-\(id)",
                    rawHash: nil, hasRAW: false,
                    modificationDate: id == "legacy" ? nil : Date(timeIntervalSince1970: 100),
                    adjustmentVersion: id == "edited" ? "resource-v1" : nil
                )
            }
            uploadRepository.recordUploadedAsset(
                localIdentifier: id, resourceType: "jpeg", filename: "image.jpg", immichId: "remote"
            )
        }
        execute("UPDATE uploaded_assets SET asset_adjustment_version = 'resource-v1' WHERE asset_id = 'receipt-only';")
        execute("""
            INSERT INTO upload_jobs (asset_id, resource_type, filename, status, created_at, updated_at)
            VALUES ('edited', 'jpeg', 'image.jpg', 'completed', 0, 0),
                   ('legacy', 'jpeg', 'image.jpg', 'completed', 0, 0);
        """)

        let background = BackgroundUploadDatabase(testingDatabasePath: databaseURL.path)
        let summary = background.commitChange(
            insertedAssetIds: [], updatedAssetIds: Set(ids), deletedAssetIds: [],
            updatedAssetModificationDates: [
                "edited": Date(timeIntervalSince1970: 120),
                "legacy": Date(timeIntervalSince1970: 100),
                "receipt-only": Date(timeIntervalSince1970: 100)
            ],
            updatedAssetAdjustmentVersions: [
                "edited": "resource-v2",
                "legacy": "resource-v1",
                "missing-date": "resource-v1",
                "receipt-only": "resource-v1"
            ],
            tokenData: Data([2])
        )

        XCTAssertEqual(summary?.retainedVersions, 1)
        XCTAssertEqual(summary?.invalidatedVersions, 3)
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: "edited"))
        XCTAssertFalse(uploadRepository.isAnyResourceUploaded(localIdentifier: "edited"))
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: "legacy"))
        XCTAssertFalse(uploadRepository.isAnyResourceUploaded(localIdentifier: "legacy"))
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: "missing-date"))
        XCTAssertFalse(uploadRepository.isAnyResourceUploaded(localIdentifier: "missing-date"))
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: "receipt-only"))
        // A matching upload receipt does not replace missing foreground hash
        // evidence: the asset still needs the normal hash pipeline.
        XCTAssertEqual(summary?.foregroundCandidatesQueued, 4)
        XCTAssertEqual(summary?.foregroundVerifiedSkipped, 0)
        XCTAssertEqual(
            Set(hashRepository.getPendingForegroundPhotoIdentifiers()),
            Set(["edited", "legacy", "missing-date", "receipt-only"])
        )
        for id in ids {
            XCTAssertTrue(queuedIds().contains(id))
        }
        XCTAssertEqual(sqlCount("SELECT COUNT(*) FROM upload_jobs WHERE status = 'completed';"), 0)
        XCTAssertEqual(background.loadChangeToken(), Data([2]))
    }

    func testBackgroundPhotoKitInvalidationFailureRollsBackTokenAndRecords() {
        let id = "edited"
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: id, primaryHash: "sha-original", rawHash: nil,
            hasRAW: false, modificationDate: Date(timeIntervalSince1970: 100),
            adjustmentVersion: "resource-v1"
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: id, resourceType: "jpeg", filename: "image.jpg", immichId: "remote"
        )
        let background = BackgroundUploadDatabase(testingDatabasePath: databaseURL.path)
        XCTAssertNotNil(background.commitChange(
            insertedAssetIds: [], updatedAssetIds: [], deletedAssetIds: [],
            updatedAssetModificationDates: [:], tokenData: Data([1])
        ))
        execute("""
            CREATE TRIGGER reject_changed_hash
            BEFORE DELETE ON hash_cache
            BEGIN SELECT RAISE(ABORT, 'forced failure'); END;
        """)

        XCTAssertNil(background.commitChange(
            insertedAssetIds: [], updatedAssetIds: [id], deletedAssetIds: [],
            updatedAssetModificationDates: [id: Date(timeIntervalSince1970: 120)],
            updatedAssetAdjustmentVersions: [id: "resource-v2"],
            tokenData: Data([2])
        ))

        XCTAssertEqual(background.loadChangeToken(), Data([1]))
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: id))
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: id))
        XCTAssertFalse(queuedIds().contains(id))
    }

    func testBackgroundPhotoKitRehashDoesNotKeepOldCompletedJobsWithoutReceipts() {
        let id = "foreground-rehashed"
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: id, primaryHash: "sha-new",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 120),
            adjustmentVersion: "resource-v1"
        )
        execute("""
            INSERT INTO upload_jobs (asset_id, resource_type, filename, status, created_at, updated_at)
            VALUES ('foreground-rehashed', 'jpeg', 'image.jpg', 'completed', 0, 0);
        """)
        let background = BackgroundUploadDatabase(testingDatabasePath: databaseURL.path)
        let summary = background.commitChange(
            insertedAssetIds: [], updatedAssetIds: [id], deletedAssetIds: [],
            updatedAssetModificationDates: [id: Date(timeIntervalSince1970: 120)],
            updatedAssetAdjustmentVersions: [id: "resource-v1"],
            tokenData: Data([1])
        )
        XCTAssertEqual(summary?.retainedVersions, 1)
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: id))
        XCTAssertEqual(sqlCount("SELECT COUNT(*) FROM upload_jobs WHERE asset_id = 'foreground-rehashed';"), 0)
        XCTAssertTrue(hashRepository.getPendingForegroundPhotoIdentifiers().isEmpty)
    }

    func testBackgroundExtensionFallsBackWhenHostHasNotMigratedVersionColumn() {
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: "legacy", primaryHash: "sha-old",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100)
        )
        // Simulate an old app-group database that the host has not migrated.
        execute("ALTER TABLE hash_cache DROP COLUMN asset_modification_date;")
        execute("ALTER TABLE hash_cache DROP COLUMN asset_adjustment_version;")
        let background = BackgroundUploadDatabase(testingDatabasePath: databaseURL.path)
        let summary = background.commitChange(
            insertedAssetIds: [], updatedAssetIds: ["legacy"], deletedAssetIds: [],
            updatedAssetModificationDates: ["legacy": Date(timeIntervalSince1970: 100)],
            updatedAssetAdjustmentVersions: ["legacy": "resource-v1"],
            tokenData: Data([1])
        )
        XCTAssertNil(summary)
        XCTAssertEqual(sqlCount("SELECT COUNT(*) FROM hash_cache WHERE asset_id = 'legacy';"), 1)
        XCTAssertNil(background.loadChangeToken())
        XCTAssertFalse(queuedIds().contains("legacy"))
    }

    func testBackgroundRetainsUnresolvedUpdatedAssetUntilPhotoKitResolvesIt() {
        let id = "updated-then-deleted"
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: id, primaryHash: "sha-old",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100),
            adjustmentVersion: "resource-v1"
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: id, resourceType: "jpeg",
            filename: "image.jpg", immichId: "remote"
        )
        execute("INSERT INTO background_upload_queue(asset_id, enqueued_at) VALUES ('updated-then-deleted', 1);")

        let background = BackgroundUploadDatabase(testingDatabasePath: databaseURL.path)
        let summary = background.commitChange(
            insertedAssetIds: [], updatedAssetIds: [id], deletedAssetIds: [],
            updatedAssetModificationDates: [:],
            updatedAssetAdjustmentVersions: [:],
            tokenData: Data([7])
        )

        XCTAssertNil(summary)
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: id))
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: id))
        XCTAssertTrue(queuedIds().contains(id))
        XCTAssertNil(background.loadChangeToken())
    }

    func testBackgroundDeletesAssetWhenPhotoKitReportsExplicitDeletion() {
        let id = "explicitly-deleted"
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: id, primaryHash: "sha-old",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100),
            adjustmentVersion: "resource-v1"
        )
        uploadRepository.recordUploadedAsset(
            localIdentifier: id, resourceType: "jpeg",
            filename: "image.jpg", immichId: "remote"
        )
        execute("INSERT INTO background_upload_queue(asset_id, enqueued_at) VALUES ('explicitly-deleted', 1);")

        let background = BackgroundUploadDatabase(testingDatabasePath: databaseURL.path)
        let summary = background.commitChange(
            insertedAssetIds: [], updatedAssetIds: [id], deletedAssetIds: [id],
            updatedAssetModificationDates: [:],
            updatedAssetAdjustmentVersions: [:],
            tokenData: Data([8])
        )

        XCTAssertNotNil(summary)
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: id))
        XCTAssertFalse(uploadRepository.isAnyResourceUploaded(localIdentifier: id))
        XCTAssertFalse(queuedIds().contains(id))
        XCTAssertEqual(background.loadChangeToken(), Data([8]))
    }

    func testForegroundPendingAssetWithRecoveredAdjustmentVersionClearsPending() {
        let id = "pending-resource-recovered"
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: id, primaryHash: "sha-old",
            rawHash: nil, hasRAW: false,
            modificationDate: Date(timeIntervalSince1970: 100),
            adjustmentVersion: "resource-v1"
        )
        execute("INSERT INTO foreground_photo_pending_assets(asset_id) VALUES ('pending-resource-recovered');")

        hashRepository.reconcileForegroundPendingAssets(snapshots: [
            PhotoAssetSnapshot(
                localIdentifier: id,
                modificationDate: Date(timeIntervalSince1970: 120),
                adjustmentVersion: "resource-v1"
            )
        ])

        XCTAssertTrue(hashRepository.getPendingForegroundPhotoIdentifiers().isEmpty)
        XCTAssertNotNil(hashRepository.getHashCache(localIdentifier: id))
    }

    func testForegroundPendingAssetRetainsCurrentBackgroundReceiptWithoutHashCache() {
        let id = "pending-current-background-receipt"
        execute("""
            INSERT INTO uploaded_assets
              (asset_id, resource_type, filename, immich_id, uploaded_at, asset_adjustment_version)
            VALUES ('pending-current-background-receipt', 'jpeg', 'image.jpg', 'remote', 100, 'resource-v1');
            INSERT INTO foreground_photo_pending_assets(asset_id)
            VALUES ('pending-current-background-receipt');
        """)

        hashRepository.reconcileForegroundPendingAssets(snapshots: [
            PhotoAssetSnapshot(
                localIdentifier: id,
                modificationDate: Date(timeIntervalSince1970: 120),
                adjustmentVersion: "resource-v1"
            )
        ])

        XCTAssertEqual(hashRepository.getPendingForegroundPhotoIdentifiers(), [id])
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: id))
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: id))
    }

    func testForegroundPendingAssetInvalidatesLegacyHashButRetainsCurrentBackgroundReceipt() {
        let id = "pending-legacy-hash-current-receipt"
        hashRepository.saveMultiResourceHashCache(
            localIdentifier: id,
            primaryHash: "legacy-hash",
            rawHash: nil,
            hasRAW: false,
            modificationDate: nil,
            adjustmentVersion: nil
        )
        execute("""
            INSERT INTO uploaded_assets
              (asset_id, resource_type, filename, immich_id, uploaded_at, asset_adjustment_version)
            VALUES ('pending-legacy-hash-current-receipt', 'jpeg', 'image.jpg', 'remote', 100, 'resource-v1');
            INSERT INTO foreground_photo_pending_assets(asset_id)
            VALUES ('pending-legacy-hash-current-receipt');
        """)

        hashRepository.reconcileForegroundPendingAssets(snapshots: [
            PhotoAssetSnapshot(
                localIdentifier: id,
                modificationDate: Date(timeIntervalSince1970: 120),
                adjustmentVersion: "resource-v1"
            )
        ])

        XCTAssertTrue(hashRepository.getPendingForegroundPhotoIdentifiers().contains(id))
        XCTAssertTrue(uploadRepository.isAnyResourceUploaded(localIdentifier: id))
        XCTAssertNil(hashRepository.getHashCache(localIdentifier: id))
    }

    private func sqlCount(_ sql: String) -> Int {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
            sqlite3_finalize(statement)
            XCTFail("Could not prepare count query")
            return -1
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            XCTFail("Could not read count query")
            return -1
        }
        return Int(sqlite3_column_int(statement, 0))
    }

    private func hexBlob(_ sql: String) -> String? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
            sqlite3_finalize(statement)
            return nil
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let bytes = sqlite3_column_blob(statement, 0) else { return nil }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
        return data.map { String(format: "%02X", $0) }.joined()
    }

    private func installDeferredCommitFailure(triggerEvent: String) {
        execute("PRAGMA foreign_keys = ON;")
        execute("CREATE TABLE commit_failure_parent (id INTEGER PRIMARY KEY);")
        execute("CREATE TABLE commit_failure_child (parent_id INTEGER REFERENCES commit_failure_parent(id) DEFERRABLE INITIALLY DEFERRED);")
        execute("""
        CREATE TRIGGER fail_server_asset_commit
        AFTER \(triggerEvent) ON server_assets_cache
        BEGIN
            INSERT INTO commit_failure_child(parent_id) VALUES (1);
        END;
        """)
    }

    private func execute(_ sql: String) {
        XCTAssertEqual(sqlite3_exec(connection.db, sql, nil, nil, nil), SQLITE_OK)
    }

    private func record(checksum: String, sourceChecksum: String? = nil, iCloudId: String?) -> ServerAssetRecord {
        ServerAssetRecord(
            immichId: "asset-1",
            checksum: checksum,
            sourceChecksum: sourceChecksum,
            originalFilename: "photo.jpg",
            assetType: "IMAGE",
            updatedAt: "2026-08-25T00:00:00Z",
            iCloudId: iCloudId,
            ownerId: "owner-1"
        )
    }
}

private extension BackgroundUploadDatabase {
    /// Commits one change on top of whatever cursor is stored, with visible
    /// asset states built from the given dates and versions.
    func commitChange(
        insertedAssetIds: Set<String>,
        updatedAssetIds: Set<String>,
        deletedAssetIds: Set<String>,
        updatedAssetModificationDates: [String: Date],
        updatedAssetAdjustmentVersions: [String: String] = [:],
        tokenData: Data
    ) -> PhotoAssetChangeCommitSummary? {
        var states: [String: PhotoAssetChangeState] = [:]
        for (id, version) in updatedAssetAdjustmentVersions {
            states[id] = PhotoAssetChangeState(
                localIdentifier: id, isHidden: false, isBurstFrame: false,
                modificationDate: updatedAssetModificationDates[id], adjustmentVersion: version
            )
        }
        return commitPersistentChange(
            insertedAssetIds: insertedAssetIds,
            updatedAssetIds: updatedAssetIds,
            deletedAssetIds: deletedAssetIds,
            assetStates: states,
            expectedTokenData: loadChangeToken(),
            tokenData: tokenData,
            allowsForegroundLockstep: true
        ).summary
    }
}
