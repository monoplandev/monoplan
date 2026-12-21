// A list's icon (`spec/data-model.md`, ListMeta `icon`): one register,
// `svg:<name>` or `svg:<name>:<colour>`, absent for the default (`file`,
// no colour). Anything else (an emoji written before 2026-12-21, or a
// name or colour this build does not know) reads as the default. The
// web's `js/web/src/listIcons.ts`, in Swift; the art is `ListIconArt`.

import Foundation

/// The colours a list's icon can take, in picker order after plain.
public enum ListColor: String, CaseIterable, Sendable {
    case red, orange, yellow, green, blue, purple

    public var token: ColorToken {
        switch self {
        case .red: return .listRed
        case .orange: return .listOrange
        case .yellow: return .listYellow
        case .green: return .listGreen
        case .blue: return .listBlue
        case .purple: return .listPurple
        }
    }
}

public struct ListIcon: Equatable, Sendable {
    /// The default icon: a list with no icon of its own.
    public static let defaultName = "file"
    public static let `default` = ListIcon(name: defaultName)

    private static let prefix = "svg:"
    private static let names = Set(ListIconArt.all.map(\.name))

    public var name: String
    public var color: ListColor?

    public init(name: String, color: ListColor? = nil) {
        self.name = name
        self.color = color
    }

    /// Read a stored value: unset, legacy or unknown values read as the
    /// default, so every list draws something.
    public init(stored: String?) {
        guard let stored, stored.hasPrefix(Self.prefix) else {
            self = .default
            return
        }
        let parts = stored.dropFirst(Self.prefix.count).split(separator: ":", omittingEmptySubsequences: false)
        guard let name = parts.first.map(String.init), Self.names.contains(name) else {
            self = .default
            return
        }
        self.name = name
        self.color = parts.count > 1 ? ListColor(rawValue: String(parts[1])) : nil
    }

    /// The value to store; nil (which clears the register) for the
    /// default.
    public var stored: String? {
        if name == Self.defaultName, color == nil { return nil }
        return Self.prefix + name + (color.map { ":\($0.rawValue)" } ?? "")
    }
}
