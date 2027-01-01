import ImageIO
import UIKit
import XCTest
@testable import YAIIU

final class CaptureTimeSidecarTests: XCTestCase {
    private let taipei = TimeZone(identifier: "Asia/Taipei")!

    /// The phone is in Taipei (+08:00) during all uploads.
    func testStatesCaptureTimeOfPhotoWithoutTimezone() throws {
        let original = kCGImagePropertyExifDateTimeOriginal
        let digitized = kCGImagePropertyExifDateTimeDigitized
        for (name, exif, createdAt, expected) in [
            ("taken in another timezone", [original: "2018:08:29 10:00:00"], "2018-08-29T01:00:00Z", "2018-08-29T10:00:00+09:00"),
            ("taken west of UTC", [original: "2018:08:29 07:30:00"], "2018-08-29T14:30:00Z", "2018-08-29T07:30:00-07:00"),
            ("taken in UTC", [original: "2018:12:29 12:00:00"], "2018-12-29T12:00:00Z", "2018-12-29T12:00:00+00:00"),
            ("half-hour offset", [original: "2018:08:29 10:00:00"], "2018-08-29T04:30:00Z", "2018-08-29T10:00:00+05:30"),
            ("saved moments later", [original: "2018:08:29 10:00:00"], "2018-08-29T01:00:36Z", "2018-08-29T10:00:00+09:00"),
            ("with sub-seconds", [original: "2018:08:29 10:00:00", kCGImagePropertyExifSubsecTimeOriginal: "023"], "2018-08-29T01:00:00Z", "2018-08-29T10:00:00.023+09:00"),
            ("only a digitized date", [digitized: "2018:08:29 10:00:00"], "2018-08-29T01:00:00Z", "2018-08-29T10:00:00+09:00"),
            ("no capture date", [:], "2018-08-29T01:00:00Z", "2018-08-29T09:00:00+08:00"),
            ("empty capture date", [original: "0000:00:00 00:00:00"], "2018-08-29T01:00:00Z", "2018-08-29T09:00:00+08:00"),
        ] as [(String, [CFString: String], String, String)] {
            for format in ["jpeg", "png"] {
                let xmp = try sidecar(exif: exif, format: format, createdAt: createdAt)
                XCTAssertEqual(try captureTime(in: xmp), expected, "\(name), \(format)")
            }
        }
    }

    /// PhotoKit took the local time for the one in Taipei, although the photo
    /// states another timezone in XMP.
    func testKeepsTimezoneStatedOnlyInXMP() throws {
        let exif = [kCGImagePropertyExifDateTimeOriginal: "2018:08:29 10:00:00"]
        for (path, date, expected) in [
            ("xmp:CreateDate", "2018-08-29T10:00:00+09:00", "2018-08-29T10:00:00+09:00"),
            ("photoshop:DateCreated", "2018-08-29T10:00:00-03:30", "2018-08-29T10:00:00-03:30"),
            ("xmp:CreateDate", "2018-08-29T10:00:00Z", "2018-08-29T10:00:00+00:00"),
            ("xmp:CreateDate", "2018-08-29T10:00:00", "2018-08-29T10:00:00+08:00"),
        ] {
            let xmp = try sidecar(exif: exif, xmp: (path, date), createdAt: "2018-08-29T02:00:00Z")
            XCTAssertEqual(try captureTime(in: xmp), expected, "\(path) \(date)")
        }
    }

    func testLeavesPhotosAloneThatNeedNoCaptureTime() throws {
        let exif = [kCGImagePropertyExifDateTimeOriginal: "2018:08:29 10:00:00"]
        let createdAt = "2018-08-29T01:00:00Z"
        XCTAssertNil(try sidecar(
            exif: exif.merging([kCGImagePropertyExifOffsetTimeOriginal: "+09:00"]) { $1 }, createdAt: createdAt
        ), "states its offset")
        XCTAssertNil(try sidecar(exif: exif, location: (35.68, 139.76), createdAt: createdAt), "has a location")
        XCTAssertNotNil(try sidecar(exif: exif, location: (0, 0), createdAt: createdAt), "empty location")
        XCTAssertNil(try sidecar(exif: exif, createdAt: "2020-01-01T04:07:00Z"), "date changed in Photos")
        XCTAssertNil(try sidecar(exif: exif, createdAt: "2018-08-31T01:00:00Z"), "two days apart")
        XCTAssertNil(try sidecar(exif: exif, mimeType: "image/heic", createdAt: createdAt), "other format")
    }

    private func sidecar(
        exif: [CFString: String],
        xmp: (path: String, value: String)? = nil,
        location: (latitude: Double, longitude: Double)? = nil,
        format: String = "jpeg",
        mimeType: String? = nil,
        createdAt: String
    ) throws -> Data? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: url) }
        var properties: [CFString: Any] = [kCGImagePropertyExifDictionary: exif]
        if let location {
            properties[kCGImagePropertyGPSDictionary] = [
                kCGImagePropertyGPSLatitude: location.latitude, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: location.longitude, kCGImagePropertyGPSLongitudeRef: "E",
            ] as [CFString: Any]
        }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4)) }
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.\(format)" as CFString, 1, nil))
        if let xmp {
            // ImageIO writes either properties or metadata, so the EXIF date is set the same way.
            let metadata = CGImageMetadataCreateMutable()
            for (key, value) in exif {
                XCTAssertTrue(CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyExifDictionary, key, value as CFString))
            }
            XCTAssertTrue(CGImageMetadataSetValueWithPath(metadata, nil, xmp.path as CFString, xmp.value as CFString))
            CGImageDestinationAddImageAndMetadata(destination, try XCTUnwrap(image.cgImage), metadata, nil)
        } else {
            CGImageDestinationAddImage(destination, try XCTUnwrap(image.cgImage), properties as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return CaptureTimeSidecar.xmp(
            forImageAt: url,
            mimeType: mimeType ?? "image/\(format)",
            createdAt: try XCTUnwrap(ISO8601DateFormatter().date(from: createdAt)),
            timeZone: taipei
        )
    }

    private func captureTime(in xmp: Data?) throws -> String {
        let xmp = try XCTUnwrap(xmp)
        XCTAssertTrue(XMLParser(data: xmp).parse())
        let match = try XCTUnwrap(String(decoding: xmp, as: UTF8.self).firstMatch(of: /exif:DateTimeOriginal="([^"]*)"/))
        return String(match.1)
    }
}
