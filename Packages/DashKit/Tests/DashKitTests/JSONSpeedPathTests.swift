import CryptoKit
import Foundation
import Testing
@testable import DashKit

/// `JSONValue.parse` reads through JSONSerialization and the compact form is written by hand:
/// both must agree with what JSONDecoder and JSONEncoder did, since stored keys hash the JSON.
struct JSONSpeedPathTests {
    static let corpus: [JSONValue] = [
        nil, true, false, 0, -0.0, 1, -42, 3.25, 0.1, 1e-7, 1e20, 123_456.789, 9_007_199_254_740_993, -9_007_199_254_740_992,
        5e-324, 1.7976931348623157e308, 9_007_199_254_740_994, 1e16, 1.5e17, 1e-5, "", "plain", "a/b \"quoted\" back\\slash", "lines\nand\ttabs\r", "\u{08}\u{0C}\u{01}\u{1F}\u{7F}",
        "é ß 😀 \u{2028} 中文", [], [:], [1, "two", nil, [true]],
        ["b": 1, "B": 2, "a10": 3, "a2": 4, "_x": 5, "Z": 6, "é": 7, "a": ["nested": ["deep": [1, 2, ["k": "v"]]]]],
        ["metadata": ["name": "billing-api-7d9f", "labels": ["app": "billing-api"], "creationTimestamp": "2026-12-08T10:00:00Z"],
         "status": ["phase": "Running", "restartCount": 3, "ready": true, "cpu": 0.25]],
    ]

    static func encoderString(_ value: JSONValue) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    @Test(arguments: corpus) func writesWhatJSONEncoderWrites(_ value: JSONValue) throws {
        #expect(value.jsonString() == (try Self.encoderString(value)))
        #expect(try value.data() == JSONEncoder.sortedCompact.encode(value))
    }

    @Test(arguments: corpus) func parsesWhatJSONDecoderParses(_ value: JSONValue) throws {
        let data = try JSONEncoder.sortedCompact.encode(value)
        #expect(try JSONValue.parse(data) == JSONDecoder().decode(JSONValue.self, from: data))
        #expect(try JSONValue.parse(data) == value)
    }

    @Test func tellsBooleansFromNumbers() throws {
        #expect(try JSONValue.parse("[true, false, 1, 0, 1.0]") == [true, false, 1, 0, 1])
        #expect(try JSONValue.parse("true") == true)
        #expect(try JSONValue.parse("0") == 0)
    }

    @Test func readsFragmentsAndWhitespace() throws {
        #expect(try JSONValue.parse(#"  "text"  "#) == "text")
        #expect(try JSONValue.parse("null") == nil)
        #expect(try JSONValue.parse(" { \"a\" : [ 1 , 2 ] } ") == ["a": [1, 2]])
    }

    @Test func invalidJSONThrowsADecodingError() {
        for text in ["", "{", "{\"a\" 1}", "nope", "[1 2]"] {
            #expect(throws: DecodingError.self) { try JSONValue.parse(text) }
        }
    }

    @Test func numbersThatArentFiniteBecomeNull() {
        #expect(JSONValue.array([.number(.nan), .number(.infinity), 1]).jsonString() == "[null,null,1]")
    }

    @Test func decodingInsideCodableTypesStillWorks() throws {
        struct Envelope: Codable, Equatable { let id: Int; let payload: JSONValue }
        let envelope = Envelope(id: 7, payload: ["list": [1, "x", nil, false, ["k": 2.5]]])
        #expect(try JSONDecoder().decode(Envelope.self, from: JSONEncoder().encode(envelope)) == envelope)
    }

    @Test func queryKeysDontMove() throws {
        let input: JSONValue = ["repo": "acme/billing-api", "number": 7, "state": "open"]
        #expect(input.jsonString() == #"{"number":7,"repo":"acme/billing-api","state":"open"}"#)
        let before = try JSONEncoder.sortedCompact.encode(input)
        #expect(input.queryKey == SHA256Hex.prefix16(before))
    }
}

enum SHA256Hex {
    /// What `queryKey` is made of: 16 hex characters of the SHA-256.
    static func prefix16(_ data: Data) -> String {
        SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

extension JSONEncoder {
    static var sortedCompact: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
