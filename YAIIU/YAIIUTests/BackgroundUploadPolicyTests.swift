import XCTest
@testable import YAIIU

final class BackgroundUploadPolicyTests: XCTestCase {
    func testFilenamesSurviveUploadHeaders() {
        for filename in [
            "測試影片.MOV", "IMG_測試.MOV", "café.jpg", "👨‍👩‍👧.heic",
            "Screenshot 2026-12-28 at 10.00.00\u{202F}AM.png", "100%.jpg", "a%20b.jpg"
        ] {
            let value = UploadFilenameHeader.encode(filename)
            XCTAssertTrue(value.utf8.allSatisfy { (0x20...0x7E).contains($0) }, value)
            XCTAssertEqual(UploadFilenameHeader.decode(value), filename)
        }
    }

    func testPlainFilenamesStayReadableForOlderProxies() {
        for filename in ["IMG_9336.MOV", "my photo (1).jpg"] {
            XCTAssertEqual(UploadFilenameHeader.encode(filename), filename)
        }
    }

    func testServerCopiesUploadOnlyWhatTheServerLacks() {
        let copies = ServerCopies(
            complete: ["done", "no-video"], primaryOnly: ["no-raw", "no-raw-no-video"], rawOnly: ["raw-only"],
            livePhotosWithoutVideo: ["no-video", "no-raw-no-video"]
        )
        func uploads(_ id: String, live: Bool, receipt: Bool = false) -> [String] {
            ["jpeg", "video", "raw"].filter {
                !copies.contains($0, of: id, isLivePhoto: live, hasUploadReceipt: receipt)
            }
        }

        XCTAssertEqual(uploads("done", live: true), [])
        XCTAssertEqual(uploads("no-video", live: true), ["video"])
        XCTAssertEqual(uploads("no-raw", live: true), ["raw"])
        XCTAssertEqual(uploads("no-raw-no-video", live: true), ["video", "raw"])
        XCTAssertEqual(uploads("raw-only", live: true), ["jpeg", "video"])
        XCTAssertEqual(uploads("unknown", live: true), ["jpeg", "video", "raw"])
        // This device uploaded a part, so the video is a separate job that may have failed.
        XCTAssertEqual(uploads("done", live: true, receipt: true), ["video"])
        // Live was turned off on the phone, or the asset is an ordinary video.
        XCTAssertEqual(uploads("no-video", live: false), [])

        XCTAssertTrue(copies.isSettled("done", isLivePhoto: true, hasUploadReceipt: false))
        XCTAssertFalse(copies.isSettled("done", isLivePhoto: true, hasUploadReceipt: true))
        XCTAssertTrue(copies.isSettled("done", isLivePhoto: false, hasUploadReceipt: true))
        XCTAssertFalse(copies.isSettled("no-video", isLivePhoto: true, hasUploadReceipt: false))
        XCTAssertFalse(copies.isSettled("no-raw", isLivePhoto: true, hasUploadReceipt: false))
    }

    func testAdjustmentVersionUsesWholeSecondsLikeImmich() {
        XCTAssertEqual(
            PhotoAssetAdjustmentVersion.make(adjustmentTimestamp: Date(timeIntervalSince1970: 1_714_566_896.75)),
            "adj:1714566896"
        )
        XCTAssertEqual(PhotoAssetAdjustmentVersion.make(adjustmentTimestamp: nil), "adj:none")
    }

    func testImmichAdjustmentTimeMapsToPhotoKitAdjustmentVersion() {
        let photoKitVersion = PhotoAssetAdjustmentVersion.make(
            adjustmentTimestamp: Date(timeIntervalSince1970: 1_714_566_896)
        )
        for stored in [
            "2024-05-01T12:34:56.000Z",
            "2024-05-01T12:34:56Z",
            "2024-05-01T12:34:56.123456Z",
            "2024-05-01T20:34:56.000+08:00"
        ] {
            XCTAssertEqual(PhotoAssetAdjustmentVersion.make(immichAdjustmentTime: stored), photoKitVersion, stored)
        }
        XCTAssertEqual(
            PhotoAssetAdjustmentVersion.make(immichAdjustmentTime: nil),
            PhotoAssetAdjustmentVersion.make(adjustmentTimestamp: nil)
        )
        XCTAssertNil(PhotoAssetAdjustmentVersion.make(immichAdjustmentTime: "not-a-date"))
    }

    func testImmichAdjustmentTimeParseMatchesISO8601Formatter() {
        let reference = ISO8601DateFormatter()
        reference.formatOptions = [.withInternetDateTime]
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<5_000 {
            let seconds = Int64.random(in: -2_000_000_000...4_000_000_000, using: &generator)
            let offsetMinutes = [0, 60, 330, 480, 525, 840, -300, -570, -720].randomElement(using: &generator)!
            let zone = TimeZone(secondsFromGMT: offsetMinutes * 60)!
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = zone
            formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
            let base = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
            let fraction = ["", ".1", ".123", ".123456"].randomElement(using: &generator)!
            let sign = offsetMinutes < 0 ? "-" : "+"
            let hhmm = String(format: "%02d:%02d", abs(offsetMinutes) / 60, abs(offsetMinutes) % 60)
            let suffix = offsetMinutes == 0 && Bool.random(using: &generator) ? "Z" : sign + hhmm
            let text = base + fraction + suffix
            let expected = reference.date(from: base + suffix).map {
                PhotoAssetAdjustmentVersion.make(adjustmentTimestamp: $0)
            }
            XCTAssertEqual(PhotoAssetAdjustmentVersion.make(immichAdjustmentTime: text), expected, text)
            XCTAssertEqual(expected, "adj:\(seconds)", text)
        }
        XCTAssertEqual(
            PhotoAssetAdjustmentVersion.parseISO8601WholeSeconds("2024-02-29T23:59:59+0130"),
            .utc(1_709_251_199 - 5_400)
        )
        XCTAssertEqual(
            PhotoAssetAdjustmentVersion.parseISO8601WholeSeconds("2024-05-01T12:34:56.789"),
            .local("2024-05-01T12:34:56")
        )
        for invalid in ["2024-05-01 12:34:56Z", "2024-05-01T12:34:56.Z", "2024-13-01T00:00:00Z",
                        "2024-05-01T12:34:56+8:00", "2024-05-01T12:34:56Zjunk", "2024-05-01"] {
            XCTAssertNil(PhotoAssetAdjustmentVersion.parseISO8601WholeSeconds(invalid), invalid)
        }
    }

    func testModificationDateFallbackNeverMatchesAdjustmentVersion() {
        let date = Date(timeIntervalSince1970: 1_714_566_896)
        XCTAssertNotEqual(
            PhotoAssetAdjustmentVersion.make(modificationDateFallback: date),
            PhotoAssetAdjustmentVersion.make(adjustmentTimestamp: date)
        )
        XCTAssertNotEqual(
            PhotoAssetAdjustmentVersion.make(modificationDateFallback: nil),
            PhotoAssetAdjustmentVersion.make(adjustmentTimestamp: nil)
        )
    }

    func testDisallowingCellularOnlyAllowsWiFi() {
        XCTAssertTrue(BackgroundUploadPolicy.canCreateNewJobs(allowCellular: false, interface: .wifi))
        XCTAssertFalse(BackgroundUploadPolicy.canCreateNewJobs(allowCellular: false, interface: .cellular))
        XCTAssertFalse(BackgroundUploadPolicy.canCreateNewJobs(allowCellular: false, interface: .other))
        XCTAssertFalse(BackgroundUploadPolicy.canCreateNewJobs(allowCellular: false, interface: .unavailable))
    }

    func testAllowingCellularAllowsWiFiAndCellularOnly() {
        XCTAssertTrue(BackgroundUploadPolicy.canCreateNewJobs(allowCellular: true, interface: .wifi))
        XCTAssertTrue(BackgroundUploadPolicy.canCreateNewJobs(allowCellular: true, interface: .cellular))
        XCTAssertFalse(BackgroundUploadPolicy.canCreateNewJobs(allowCellular: true, interface: .other))
        XCTAssertFalse(BackgroundUploadPolicy.canCreateNewJobs(allowCellular: true, interface: .unavailable))
    }
    func testNewJobRequestDisallowsCellularWhenPreferenceIsOff() {
        XCTAssertFalse(BackgroundUploadPolicy.allowsCellularAccess(for: .newJob, allowCellular: false))
        XCTAssertTrue(BackgroundUploadPolicy.allowsCellularAccess(for: .newJob, allowCellular: true))
    }
    func testRetryRequestRemainsAllowedOnCellular() {
        XCTAssertTrue(BackgroundUploadPolicy.allowsCellularAccess(for: .retry, allowCellular: false))
    }

    func testUnknownNetworkDoesNotCreateJobs() {
        XCTAssertFalse(BackgroundUploadPolicy.canCreateNewJobs(allowCellular: false, interface: .unknown))
        XCTAssertFalse(BackgroundUploadPolicy.canCreateNewJobs(allowCellular: true, interface: .unknown))
    }

    func testUnavailableNetworkDoesNotCreateJobs() {
        XCTAssertFalse(BackgroundUploadPolicy.canCreateNewJobs(allowCellular: true, interface: .unavailable))
    }
    func testIsolationGroupsPreserveAssetSiblings() {
        let jobs = [
            ("asset-a", "heic"), ("asset-b", "jpeg"),
            ("asset-a", "raw"), ("asset-c", "heic")
        ]
        let groups = BackgroundUploadPolicy.isolationGroups(
            jobs, maxGroups: 2, assetIdentifier: { $0.0 }
        )
        XCTAssertEqual(groups.map { $0.map { $0.1 } }, [["heic", "raw"], ["jpeg"]])
    }

    func testIsolationGroupsEnforceBoundAndReturnEmptyForZeroLimit() {
        let jobs = ["a", "b", "a", "c", "d"]
        let bounded = BackgroundUploadPolicy.isolationGroups(
            jobs, maxGroups: 2, assetIdentifier: { $0 }
        )
        XCTAssertEqual(bounded, [["a", "a"], ["b"]])
        let empty = BackgroundUploadPolicy.isolationGroups(
            jobs, maxGroups: 0, assetIdentifier: { $0 }
        )
        XCTAssertTrue(empty.isEmpty)
    }

}

final class InitialServerMatchTests: XCTestCase {
    private let suite = "InitialServerMatchTests.\(UUID().uuidString)"
    private var preferences: UserDefaults!
    private let login = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        preferences = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        preferences.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testExtensionWaitsUntilTheAppComparedTheLibrary() {
        let app = InitialServerMatch(preferences: preferences)
        let uploadExtension = InitialServerMatch(preferences: preferences)
        app.require(at: login)
        XCTAssertTrue(uploadExtension.blocksNewUploads(at: login.addingTimeInterval(60)))
        app.complete(startedAt: login.addingTimeInterval(30))
        XCTAssertFalse(uploadExtension.blocksNewUploads(at: login.addingTimeInterval(61)))
    }

    /// Installs that were already logged in before this version must keep uploading.
    func testNothingWaitsWithoutANewLogin() {
        XCTAssertFalse(InitialServerMatch(preferences: preferences).blocksNewUploads(at: login))
        XCTAssertFalse(InitialServerMatch(preferences: nil).blocksNewUploads(at: login))
    }

    func testBackupStartsAnywayWhenTheAppIsNotOpenedAgain() {
        let match = InitialServerMatch(preferences: preferences)
        match.require(at: login)
        XCTAssertTrue(match.blocksNewUploads(at: login.addingTimeInterval(InitialServerMatch.waitLimit - 1)))
        XCTAssertFalse(match.blocksNewUploads(at: login.addingTimeInterval(InitialServerMatch.waitLimit)))
        XCTAssertFalse(match.blocksNewUploads(at: login.addingTimeInterval(-3600)), "clock set back")
    }

    func testComparisonStartedBeforeTheFlagsWereClearedDoesNotCount() {
        let match = InitialServerMatch(preferences: preferences)
        match.require(at: login)
        match.complete(startedAt: login.addingTimeInterval(-1))
        XCTAssertTrue(match.blocksNewUploads(at: login.addingTimeInterval(1)))
    }
}

final class BackgroundUploadCreationRecoveryTests: XCTestCase {
    private var suites = [String]()

    override func tearDown() {
        for suite in suites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        super.tearDown()
    }

    private func makePreferences() -> UserDefaults {
        let suite = "BackgroundUploadCreationRecoveryTests.\(UUID().uuidString)"
        suites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    func testInternalCreationFailureGetsOnlyOneRecoveryAcrossExtensionInstances() {
        let preferences = makePreferences()
        let error = NSError(domain: "PHPhotosErrorDomain", code: -1)
        let first = BackgroundUploadCreationRecovery(preferences: preferences)
        XCTAssertTrue(first.requestRetry(after: error))
        XCTAssertFalse(first.requestRetry(after: error))
        let relaunched = BackgroundUploadCreationRecovery(preferences: preferences)
        XCTAssertFalse(relaunched.requestRetry(after: error))
    }

    func testSuccessfulCreationAllowsRecoveryOfALaterFailure() {
        let recovery = BackgroundUploadCreationRecovery(preferences: makePreferences())
        let error = NSError(domain: "PHPhotosErrorDomain", code: -1)
        XCTAssertTrue(recovery.requestRetry(after: error))
        recovery.recordSuccessfulCreation()
        XCTAssertTrue(recovery.requestRetry(after: error))
        XCTAssertFalse(recovery.requestRetry(after: error))
    }

    func testOtherErrorsDoNotConsumeOrReceiveStateRecovery() {
        let recovery = BackgroundUploadCreationRecovery(preferences: makePreferences())
        XCTAssertFalse(recovery.requestRetry(after: NSError(domain: NSURLErrorDomain, code: -1)))
        XCTAssertFalse(recovery.requestRetry(after: NSError(domain: "PHPhotosErrorDomain", code: 3201)))
        XCTAssertTrue(recovery.requestRetry(after: NSError(domain: "PHPhotosErrorDomain", code: -1)))
    }

    func testMissingPersistentStorageDoesNotAllowUnboundedRecoveryOnRelaunch() {
        let recovery = BackgroundUploadCreationRecovery(preferences: nil)
        XCTAssertFalse(recovery.requestRetry(after: NSError(domain: "PHPhotosErrorDomain", code: -1)))
    }
}
