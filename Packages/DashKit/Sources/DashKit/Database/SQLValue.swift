import Foundation

/// A value as SQLite stores it.
public enum SQLValue: Sendable, Hashable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)
}

/// What can be bound to a `?` in a statement: `db.run("INSERT INTO notes VALUES (?, ?)", id, title)`.
/// A `nil` is bound as NULL. Dates are stored as seconds since 1970, UUIDs as text, booleans as 0 or 1.
public protocol SQLConvertible: Sendable {
    var sqlValue: SQLValue { get }
}

extension SQLValue: SQLConvertible {
    public var sqlValue: SQLValue { self }
}

extension String: SQLConvertible {
    public var sqlValue: SQLValue { .text(self) }
}

extension Int: SQLConvertible {
    public var sqlValue: SQLValue { .integer(Int64(self)) }
}

extension Int64: SQLConvertible {
    public var sqlValue: SQLValue { .integer(self) }
}

extension Double: SQLConvertible {
    public var sqlValue: SQLValue { .real(self) }
}

extension Bool: SQLConvertible {
    public var sqlValue: SQLValue { .integer(self ? 1 : 0) }
}

extension Data: SQLConvertible {
    public var sqlValue: SQLValue { .blob(self) }
}

extension Date: SQLConvertible {
    public var sqlValue: SQLValue { .real(timeIntervalSince1970) }
}

extension UUID: SQLConvertible {
    public var sqlValue: SQLValue { .text(uuidString) }
}

/// One row of an answer, read by column name: `row.string("title")`. A NULL, or a column the
/// answer doesn't have, reads as nil.
public struct SQLRow: Sendable, Hashable {
    /// Column names, in the statement's order.
    public let columns: [String]
    public let values: [SQLValue]

    init(columns: [String], values: [SQLValue]) {
        self.columns = columns
        self.values = values
    }

    public subscript(_ column: String) -> SQLValue {
        columns.firstIndex(of: column).map { values[$0] } ?? .null
    }

    public func string(_ column: String) -> String? {
        switch self[column] {
        case .text(let text): text
        case .integer(let number): String(number)
        case .real(let number): String(number)
        case .null, .blob: nil
        }
    }

    public func int(_ column: String) -> Int? {
        switch self[column] {
        case .integer(let number): Int(number)
        case .real(let number): Int(exactly: number.rounded(.towardZero))
        case .text(let text): Int(text)
        case .null, .blob: nil
        }
    }

    public func double(_ column: String) -> Double? {
        switch self[column] {
        case .integer(let number): Double(number)
        case .real(let number): number
        case .text(let text): Double(text)
        case .null, .blob: nil
        }
    }

    public func bool(_ column: String) -> Bool? { int(column).map { $0 != 0 } }
    public func date(_ column: String) -> Date? { double(column).map { Date(timeIntervalSince1970: $0) } }
    public func uuid(_ column: String) -> UUID? { string(column).flatMap(UUID.init(uuidString:)) }

    public func data(_ column: String) -> Data? {
        if case .blob(let data) = self[column] { data } else { nil }
    }

    /// The row as JSON, for tools and DashQL. Blobs are left out: they mean nothing to a reader.
    public var json: JSONValue {
        var object: [String: JSONValue] = [:]
        for (column, value) in zip(columns, values) {
            switch value {
            case .null: object[column] = .null
            case .integer(let number): object[column] = .number(Double(number))
            case .real(let number): object[column] = .number(number)
            case .text(let text): object[column] = .string(text)
            case .blob: break
            }
        }
        return .object(object)
    }
}
