import Foundation

enum ListenSpeed: String, CaseIterable, Identifiable {
    case slow = "0.75"
    case one = "1"
    case quarter = "1.25"
    case half = "1.5"
    case fast = "1.75"
    case two = "2"

    var id: String { rawValue }

    var rate: Float {
        switch self {
        case .slow: return 0.75
        case .fast: return 1.75
        case .one: return 1
        case .quarter: return 1.25
        case .half: return 1.5
        case .two: return 2
        }
    }

    var label: String {
        switch self {
        case .slow: return "0.75×"
        case .fast: return "1.75×"
        case .one: return "1×"
        case .quarter: return "1.25×"
        case .half: return "1.5×"
        case .two: return "2×"
        }
    }

    static let bookSegmentedCases: [Self] = [.one, .quarter, .half, .two]
    var bookSpeed: Self { Self.bookSegmentedCases.contains(self) ? self : .one }
    var next: Self {
        switch self {
        case .slow, .two: return .one
        case .one: return .quarter
        case .quarter: return .half
        case .half: return .fast
        case .fast: return .two
        }
    }

    static func stored(_ raw: String?) -> ListenSpeed {
        guard let raw, let match = ListenSpeed(rawValue: raw) else { return .one }
        return match
    }
}

struct PlaybackSpeeds {
    private let defaults: UserDefaults
    private let globalKey = "PrivateListen.speed"
    private let episodePrefix = "PrivateListen.episodeSpeed."

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func showKey(_ show: String?) -> String? {
        guard let name = show?.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping,
              !name.isEmpty, name != "未分类" else { return nil }
        return "PrivateListen.showSpeed." + name
    }

    func value(for mediaKey: String?, legacyID: String? = nil, show: String? = nil) -> ListenSpeed {
        for key in [mediaKey, legacyID].compactMap({ $0 }) {
            if let raw = defaults.object(forKey: episodePrefix + key) as? String, let speed = ListenSpeed(rawValue: raw) {
                return speed
            }
        }
        if let key = showKey(show), let raw = defaults.object(forKey: key) as? String,
           let speed = ListenSpeed(rawValue: raw) { return speed }
        return ListenSpeed.stored(defaults.object(forKey: globalKey) as? String)
    }

    func set(_ speed: ListenSpeed, for mediaKey: String?, show: String? = nil) {
        if mediaKey != nil, let key = showKey(show) { defaults.set(speed.rawValue, forKey: key) }
        defaults.set(speed.rawValue, forKey: mediaKey.map { episodePrefix + $0 } ?? globalKey)
    }
}
