import Foundation
import ImageIO

/// States the capture time of a photo that does not tell its timezone. Without
/// it, Immich takes the local time in the photo for UTC. The photo itself has to
/// stay as it is, because Immich recognizes a duplicate only by the checksum of
/// the file.
enum CaptureTimeSidecar {
    /// XMP to upload along with the photo, or nil when Immich needs none.
    ///
    /// `createdAt` is PhotoKit's creation date, so its distance to the local time
    /// in the photo is the timezone offset. A photo without a capture time gets
    /// `createdAt` in `timeZone`.
    static func xmp(
        forImageAt fileURL: URL,
        mimeType: String,
        createdAt: Date,
        timeZone: TimeZone = .current
    ) -> Data? {
        // Other formats, such as camera RAW, HEIF and video, normally state their timezone.
        guard ["image/jpeg", "image/png"].contains(mimeType),
              let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else { return nil }
        let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        guard exif[kCGImagePropertyExifOffsetTimeOriginal as String] == nil,
              exif[kCGImagePropertyExifOffsetTimeDigitized as String] == nil,
              !hasLocation(properties),
              let captureTime = captureTime(
                  exif: exif, statedOffset: offsetStatedInXMP(of: source), createdAt: createdAt, timeZone: timeZone
              ) else { return nil }
        return Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/">\
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">\
        <rdf:Description rdf:about="" xmlns:exif="http://ns.adobe.com/exif/1.0/" \
        exif:DateTimeOriginal="\(captureTime)"/></rdf:RDF></x:xmpmeta>
        """.utf8)
    }

    /// Immich finds the timezone of a location by itself. Some cameras write 0, 0
    /// when they have none.
    private static func hasLocation(_ properties: [String: Any]) -> Bool {
        guard let gps = properties[kCGImagePropertyGPSDictionary as String] as? [String: Any],
              let latitude = gps[kCGImagePropertyGPSLatitude as String] as? Double,
              let longitude = gps[kCGImagePropertyGPSLongitude as String] as? Double else { return false }
        return latitude != 0 || longitude != 0
    }

    /// XMP dates can carry an offset, which ImageIO leaves out of the EXIF dates.
    /// PhotoKit may have missed it as well, so it wins over the calculated one.
    private static func offsetStatedInXMP(of source: CGImageSource) -> Int? {
        guard let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil) else { return nil }
        for path in ["photoshop:DateCreated", "xmp:CreateDate"] {
            guard let date = CGImageMetadataCopyStringValueWithPath(metadata, nil, path as CFString) as String? else { continue }
            if date.hasSuffix("Z") { return 0 }
            if let match = date.firstMatch(of: /([+-])(\d\d):(\d\d)$/), let hours = Int(match.2), let minutes = Int(match.3) {
                return (match.1 == "-" ? -1 : 1) * (hours * 3_600 + minutes * 60)
            }
        }
        return nil
    }

    /// Offsets are multiples of 15 minutes; some apps save a photo moments after
    /// taking it. nil when the photo and PhotoKit do not describe the same moment,
    /// for example because the date was changed in Photos.
    private static func offset(of local: Date, takenAt createdAt: Date) -> Int? {
        let distance = local.timeIntervalSince(createdAt)
        let offset = (distance / 900).rounded() * 900
        guard abs(distance - offset) <= 60, (-12 * 3_600...14 * 3_600).contains(offset) else { return nil }
        return Int(offset)
    }

    private static func captureTime(
        exif: [String: Any], statedOffset: Int?, createdAt: Date, timeZone: TimeZone
    ) -> String? {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(secondsFromGMT: 0)
        parser.dateFormat = "yyyy:MM:dd HH:mm:ss"
        for (dateKey, subsecondKey) in [
            (kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifSubsecTimeOriginal),
            (kCGImagePropertyExifDateTimeDigitized, kCGImagePropertyExifSubsecTimeDigitized),
        ] {
            guard let text = exif[dateKey as String] as? String,
                  let local = parser.date(from: text) else { continue }
            guard let offset = statedOffset ?? offset(of: local, takenAt: createdAt) else { return nil }
            let subseconds = (exif[subsecondKey as String] as? String).flatMap { Int($0) == nil ? nil : ".\($0)" } ?? ""
            parser.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
            return parser.string(from: local) + subseconds + formattedOffset(offset)
        }
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        return formatter.string(from: createdAt)
    }

    private static func formattedOffset(_ seconds: Int) -> String {
        String(format: "%@%02d:%02d", seconds < 0 ? "-" : "+", abs(seconds) / 3_600, abs(seconds) % 3_600 / 60)
    }
}
