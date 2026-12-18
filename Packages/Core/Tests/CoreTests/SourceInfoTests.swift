import Foundation
import Testing
@testable import Core

struct SourceInfoTests {
    @Test func providerRawValuesAreStable() {
        #expect(Provider.allCases.map(\.rawValue) == ["youtube", "bandcamp", "archive", "jamendo", "import", "mashup", "yandex",
                                                       "soundcloud", "zaycev"])
    }

    @Test func passportRoundTripsThroughJSON() throws {
        let passport = Passport(
            provider: .youtube,
            providerID: "abc123XYZ_-",
            source: SourceInfo(codec: .opus, container: .webm, kbps: 137, lossless: false, sampleRate: 48_000),
            fetchedAt: Date(timeIntervalSince1970: 1_796_486_400)
        )
        let data = try JSONEncoder().encode(passport)
        #expect(try JSONDecoder().decode(Passport.self, from: data) == passport)
    }
}
