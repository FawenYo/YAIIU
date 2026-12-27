import XCTest
@testable import YAIIU

final class PhotoIdentifierStorageTests: XCTestCase {
    private let standard = "9F983DBA-EC35-42B8-8773-B597CF782EDD/L0/001"
    private let nullUUID = "00000000-0000-0000-0000-000000000000/L0/001"
    /// Each differs from `standard` only in spelling, so none may share its entry.
    private let unusual = [
        "9f983dba-ec35-42b8-8773-b597cf782edd/L0/001",
        "9F983DBA-EC35-42B8-8773-B597CF782EDD/L0/002",
        "9F983DBA-EC35-42B8-8773-B597CF782EDD",
        "9F983DBAAEC35-42B8-8773-B597CF782EDD/L0/001",
        "9F983DBA-EC35-42B8-8773-B597CF782EDG/L0/001",
        "相片/L0/001",
        ""
    ]

    func testEveryIdentifierKeepsItsOwnStatus() {
        var table = PhotoStatusTable()
        table[standard] = .uploaded
        for identifier in unusual {
            XCTAssertNil(table[identifier], identifier)
            table[identifier] = .notUploaded
        }
        XCTAssertEqual(table[standard], .uploaded)
        XCTAssertEqual(table.count, unusual.count + 1)

        table.merge([standard: .error, unusual[0]: .uploaded])
        XCTAssertEqual(table[standard], .error)
        XCTAssertEqual(table[unusual[0]], .uploaded)
        XCTAssertEqual(table[unusual[1]], .notUploaded)
        XCTAssertEqual(table.count, unusual.count + 1)
    }

    func testListReturnsIdentifiersUnchangedAndInOrder() {
        let identifiers = [unusual[0], standard] + unusual.dropFirst() + [nullUUID]
        let list = PhotoIdentifierList(identifiers)

        XCTAssertEqual(Array(list), identifiers)
        for (index, identifier) in identifiers.enumerated() {
            XCTAssertEqual(list.firstIndex(of: identifier), index, identifier)
        }
        XCTAssertNil(PhotoIdentifierList([unusual[0]]).firstIndex(of: nullUUID))
    }
}
