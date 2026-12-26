import UIKit
import XCTest
@testable import YAIIU

final class PhotoPreviewStateTests: XCTestCase {
    private let photoSize = CGSize(width: 4032, height: 3024)

    private func image(_ width: CGFloat, _ height: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { _ in }
    }

    func testCloudPhotoShowsPreviewUntilDownloadFinishes() {
        var state = PhotoPreviewState(placeholder: nil, photoSize: photoSize)
        let preview = image(160, 120), final = image(2622, 1966)
        state.startLoading()

        state.receivePreview(preview)
        state.updateProgress(0.5)
        XCTAssertTrue(state.image === preview)
        XCTAssertEqual(state.phase, .loading(progress: 0.5))

        state.finish(with: final)
        XCTAssertTrue(state.image === final)
        XCTAssertEqual(state.phase, .loaded)

        state.updateProgress(0.9)
        state.receivePreview(preview)
        XCTAssertTrue(state.image === final)
        XCTAssertEqual(state.phase, .loaded)
    }

    func testPreviewNeverLowersQualityOfPlaceholder() {
        let placeholder = image(1311, 983)
        var state = PhotoPreviewState(placeholder: placeholder, photoSize: photoSize)
        state.receivePreview(image(160, 120))
        XCTAssertTrue(state.image === placeholder)
    }

    func testWholePreviewReplacesSharperSquareCrop() {
        var state = PhotoPreviewState(placeholder: image(400, 400), photoSize: photoSize)
        let preview = image(160, 120)
        state.receivePreview(preview)
        XCTAssertTrue(state.image === preview)
    }

    func testFailedDownloadKeepsPreviewAndCanRetry() {
        let placeholder = image(160, 120)
        var state = PhotoPreviewState(placeholder: placeholder, photoSize: photoSize)
        state.finish(with: nil)
        XCTAssertTrue(state.image === placeholder)
        XCTAssertEqual(state.phase, .failed)

        state.startLoading()
        XCTAssertEqual(state.phase, .loading(progress: nil))
    }

    func testFailedZoomUpgradeKeepsFinalImage() {
        let final = image(2622, 1966)
        var state = PhotoPreviewState(placeholder: nil, photoSize: photoSize)
        state.finish(with: final)
        state.startLoading()
        state.finish(with: nil)
        XCTAssertTrue(state.image === final)
        XCTAssertEqual(state.phase, .loaded)
    }
}
