import Foundation
import Testing
@testable import Core

@Suite("Changelog")
struct ChangelogTests {
    @Test("A build number reads as the UTC time it was archived, as year.MMdd.HHmmss with leading zeros dropped")
    func buildTime() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        let made = try #require(Changelog.buildTime("2026.1128.235525"))
        #expect(utc.dateComponents([.year, .month, .day, .hour, .minute, .second], from: made)
            == DateComponents(year: 2026, month: 11, day: 28, hour: 23, minute: 55, second: 25))

        let unpadded = try #require(Changelog.buildTime("2026.1129.3951"))
        #expect(utc.dateComponents([.month, .day, .hour, .minute, .second], from: unpadded)
            == DateComponents(month: 11, day: 29, hour: 0, minute: 39, second: 51))

        #expect(Changelog.buildTime("dev") == nil)
    }
}
