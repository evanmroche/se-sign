#if DEBUG && (os(macOS) || targetEnvironment(simulator))
import SwiftUI

/// One state of a screen, filled with invented data. The view must come from the real screen code.
@MainActor
public struct Sample {
    /// Where the Mac shows it. The iPhone always uses the whole screen.
    public enum Place {
        /// As large as the view wants to be.
        case fit
        /// A window with a title bar and this content size.
        case window(CGFloat, CGFloat)
        /// The floating panel of the approval card.
        case panel
    }

    public let id: String
    public let place: Place
    /// The switches in UserDefaults, for example `[Theme.showDetailsKey: true]`.
    public let settings: [String: Bool]
    /// The last words of the long texts. The picture must show them, or a text is cut.
    public let ends: [String]
    private let view: @MainActor () -> AnyView

    public init<V: View>(_ id: String, _ place: Place = .fit, settings: [String: Bool] = [:], ends: [String] = [],
                         @ViewBuilder view: @escaping @MainActor () -> V) {
        self.id = id
        self.place = place
        self.settings = settings
        self.ends = ends
        self.view = { AnyView(view()) }
    }

    /// 15 January 2027, 09:41 UTC. Samples count each date from here.
    public nonisolated static let now = Date(timeIntervalSince1970: 1_800_006_060)

    /// The view with the fixed clock, place, and language, and with no motion.
    public func screen(defaults: UserDefaults) -> some View {
        for (key, on) in settings { defaults.set(on, forKey: key) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        calendar.locale = Locale(identifier: "en_US")
        return view()
            .environment(\.now, { Self.now })
            .environment(\.timeZone, .gmt)
            .environment(\.locale, Locale(identifier: "en_US"))
            .environment(\.calendar, calendar)
            .environment(\.lessMotion, true)
            .defaultAppStorage(defaults)
            .transaction { $0.disablesAnimations = true }
    }

    /// For the formatters outside of a view. Call it first in the process.
    public static func fixProcess() {
        NSTimeZone.default = .gmt
        let d = UserDefaults.standard
        var arguments = d.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["AppleLocale"] = "en_US"
        arguments["AppleLanguages"] = ["en"]
        d.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }
}

/// A group of samples. Make a subclass in a file of its own, in any module: `SampleRegistry` finds it.
/// There is no list to add it to, so two people can add samples without a conflict.
@MainActor
open class SampleSet: NSObject {
    public required override init() { super.init() }
    open var samples: [Sample] { [] }
    open var motions: [Motion] { [] }
}

@MainActor
public enum SampleRegistry {
    /// The samples of this program, in the order of `SampleState.all`.
    public static let all: [Sample] = {
        let order = Dictionary(uniqueKeysWithValues: SampleState.all.enumerated().map { ($1.id, $0) })
        return found.sorted { (order[$0.id] ?? .max, $0.id) < (order[$1.id] ?? .max, $1.id) }
    }()

    /// The changes that can be recorded.
    static let allMotions: [Motion] = sets.flatMap(\.motions)
    private static let found: [Sample] = sets.flatMap(\.samples)

    private static let sets: [SampleSet] = {
        // The modules of the package and the app are in one image. The classes of the system stay out: some
        // of them crash when a list of all classes only touches them.
        var count: UInt32 = 0
        guard let image = class_getImageName(SampleSet.self), let names = objc_copyClassNamesForImage(image, &count) else { return [] }
        defer { free(UnsafeMutableRawPointer(mutating: names)) }
        return (0..<Int(count)).compactMap { i -> SampleSet? in
            guard let c = objc_lookUpClass(names[i]), class_getSuperclass(c) == SampleSet.self, let set = c as? SampleSet.Type else { return nil }
            return set.init()
        }
    }()

    /// The samples that `wanted` names (`SampleState.matching`).
    public static func matching(_ wanted: String, mac: Bool) -> [(state: SampleState, sample: Sample)] {
        let samples = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return SampleState.matching(wanted, mac: mac).compactMap { s in samples[s.id].map { (s, $0) } }
    }

    /// The listed states that have no sample yet.
    public static func missing(_ wanted: String, mac: Bool) -> [String] {
        let known = Set(all.map(\.id) + allMotions.map(\.id))
        return SampleState.matching(wanted, mac: mac).map(\.id).filter { !known.contains($0) }
    }

    /// What is wrong with the samples themselves. A test wants it empty.
    public static var problems: [String] {
        let listed = Set(SampleState.all.map(\.id))
        let ids = found.map(\.id) + allMotions.map(\.id)
        return Set(ids).sorted().flatMap { id in
            (listed.contains(id) ? [] : ["\(id) is not a listed state"])
                + (ids.filter { $0 == id }.count > 1 ? ["\(id) has two samples"] : [])
        }
    }
}

/// What the tools write beside each picture, as `<name>.json`.
public struct SampleReport: Codable {
    public var id: String
    /// The name of the picture, without its ending: `<id>__<look>`.
    public var name: String
    /// Each one fails the run.
    public var problems: [String]
    /// For the person who looks at the picture.
    public var notes: [String]
    public var ends: [String]
    /// Texts that end with an ellipsis on purpose, for example "New key…".
    public var ellipses: [String]
    /// What VoiceOver finds, in its order: `role "label" value="" hint="" traits WxH`.
    public var spoken: [String] = []

    public init(id: String, name: String, problems: [String], notes: [String], ends: [String], ellipses: [String]) {
        self.id = id
        self.name = name
        self.problems = problems
        self.notes = notes
        self.ends = ends
        self.ellipses = ellipses
    }

    public var json: Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return (try? e.encode(self)) ?? Data()
    }
}
#endif
