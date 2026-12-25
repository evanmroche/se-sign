import Foundation

/// What a screen shows about updates: the newest release, and one row for each part. A plain value,
/// so that a sample can hold any state. The desk fills it from its update engine.
public struct FleetSnapshot: Equatable {
    public var release: ReleasePhase
    /// The newest release that this Mac has checked itself.
    public var target: ReleaseTarget?
    /// The version of this Mac's app, for example "1.4.0".
    public var version: String
    /// When the last check ended.
    public var checkedAt: Date?
    /// When the last update of every part ended.
    public var doneAt: Date?
    /// How many parts it changed.
    public var doneParts: Int
    /// "Install updates automatically".
    public var automatic: Bool
    /// In the order of the update. A row never moves.
    public var parts: [PartSnapshot]
    /// Paired with the same relays, but not updated from this Mac.
    public var otherDevices: [OtherDevice]
    /// They can be true beside any release phase.
    public var notes: Set<FleetNote>
    /// "Check for updates automatically".
    public var checksByItself = true
    /// This Mac's next version is built and waits for a click, or it is being built for that.
    public var hasPrepared = false
    public var isPreparing = false
    /// A check or an install runs on this Mac.
    public var busy: Bool
    /// The update began: automatic updates are on, the owner clicked, or a part works.
    public var started: Bool
    /// This process has checked the release, and the last check did not refuse it. Only then a command
    /// may hold its commit.
    public var checked: Bool
    /// The source that this Mac follows, when it is not the usual one and a server can read it.
    public var repo: String?
    /// The engine's own words about the last check and the trusted signers, for the details only.
    public var rawProblem: String
    /// The name of a relay that this Mac is too old for: it cannot answer its requests.
    public var newerRelay: String?
    public var phone: PhoneWay

    public init(release: ReleasePhase = .unchecked, target: ReleaseTarget? = nil, version: String = "", checkedAt: Date? = nil,
                doneAt: Date? = nil, doneParts: Int = 0, automatic: Bool = false, parts: [PartSnapshot] = [], otherDevices: [OtherDevice] = [],
                notes: Set<FleetNote> = [], busy: Bool = false, started: Bool = false, checked: Bool = false, repo: String? = nil,
                rawProblem: String = "", newerRelay: String? = nil, phone: PhoneWay = PhoneWay()) {
        self.release = release
        self.target = target
        self.version = version
        self.checkedAt = checkedAt
        self.doneAt = doneAt
        self.doneParts = doneParts
        self.automatic = automatic
        self.parts = parts
        self.otherDevices = otherDevices
        self.notes = notes
        self.busy = busy
        self.started = started
        self.checked = checked
        self.repo = repo
        self.rawProblem = rawProblem
        self.newerRelay = newerRelay
        self.phone = phone
    }

    /// The version that one click installs now, for example "1.4.0". nil: there is none, it still gets ready, or
    /// the update starts by itself.
    public var readyUpdate: String? {
        guard let target, checked, canUpdate, !started, release != .refused, release != .rewritten, parts.contains(where: { $0.phase == .behind }),
              hasPrepared || parts.contains(where: { $0.kind == .mac && $0.state == .current }) else { return nil }
        return target.release
    }

    public var canUpdate: Bool { release != .unavailable && release != .noSigners }
}

/// How the iPhone gets a new version, and what this Mac has for that.
public struct PhoneWay: Equatable {
    public var testFlight: Bool
    /// False: the file with this setting cannot be read, so nothing starts for the iPhone.
    public var readable: Bool
    /// The ID of the upload key. Nil: there is no key.
    public var keyID: String?
    /// The owner agreed that this Mac sends each version without a question.
    public var sendsAlone: Bool
    /// Touch ID cannot be used, so the login password opens the key.
    public var usesPassword: Bool
    /// Apple's number for the app.
    public var appNumber: String?
    /// Nil: not read yet.
    public var signing: Signing?
    /// Xcode is on this Mac, chosen or not.
    public var hasXcode: Bool
    /// The file with the build settings is there.
    public var hasSettings: Bool

    public enum Signing: Equatable {
        case ready
        case endsSoon(Date)
        case missing
    }

    public init(testFlight: Bool = false, readable: Bool = true, keyID: String? = nil, sendsAlone: Bool = false, usesPassword: Bool = false,
                appNumber: String? = nil, signing: Signing? = nil, hasXcode: Bool = false, hasSettings: Bool = true) {
        self.testFlight = testFlight
        self.readable = readable
        self.keyID = keyID
        self.sendsAlone = sendsAlone
        self.usesPassword = usesPassword
        self.appNumber = appNumber
        self.signing = signing
        self.hasXcode = hasXcode
        self.hasSettings = hasSettings
    }

    /// What the owner uses to open the key.
    public var opener: String { usesPassword ? "login password" : "Touch ID" }
}

public struct ReleaseTarget: Equatable {
    /// All 40 characters.
    public var commit: String
    /// For example "1.4.0".
    public var release: String

    public init(commit: String, release: String) {
        self.commit = commit
        self.release = release
    }
}

/// What the last check of the release said.
public enum ReleasePhase: Equatable {
    case unchecked, checking
    /// This Mac's app has the newest release. Another part can still be behind.
    case current
    /// The same, and newer work exists that is not a release yet.
    case notARelease
    case available
    /// The newest commit is not signed by a trusted key.
    case refused
    /// The history of the branch was rewritten.
    case rewritten
    /// The next automatic check.
    case checkFailed(next: Date?)
    /// No relay answers, so the update waits.
    case stopped
    /// This Mac was not installed from a release.
    case unavailable
    /// The list of trusted signers is missing.
    case noSigners
}

/// Something that the owner should finish. Updates still work.
public enum FleetNote: Equatable {
    /// The app and its update record do not agree.
    case mismatch
    /// The installed version has a new start file.
    case startFile
    /// The installed version names other signing keys than this Mac trusts.
    case signers
}

/// One part of the system: a relay, this Mac, or the iPhone.
public struct PartSnapshot: Equatable, Identifiable {
    public enum Kind: Equatable {
        case relay
        /// The relay on this Mac.
        case macRelay
        case mac, phone
    }

    public enum State: Equatable { case current, waiting, updating, failed, needsYou }

    /// The relay's rk, or a fixed word for this Mac and the iPhone. `DeskActions.retry` takes it.
    public var id: String
    public var name: String
    public var kind: Kind
    /// The version it runs, for example "1.3.2+1a2b3c4". Empty: not known. A relay's own claim.
    public var version: String
    public var state: State
    public var phase: PartPhase
    /// The step that runs. nil: none.
    public var step: PartStep?
    /// When the try that runs now started.
    public var started: Date?
    /// The next automatic try.
    public var nextTry: Date?
    /// When the app on the iPhone stops working. In the phase `signing`: when this Mac can sign no new one.
    public var ends: Date?
    /// When it got another version, and when the last try failed.
    public var updated: Date?
    public var failed: Date?
    /// No try starts by itself any more. A relay then skips this release until its owner allows it.
    public var stopped: Bool
    /// The iPhone app for TestFlight: its build number, if a built copy waits here, and when Apple got
    /// it and ended its check.
    public var build: String?
    public var hasCopy: Bool
    public var sent: Date?
    public var ready: Date?
    /// Of a relay: it no longer knows this Mac, when it answered last, and why it does not now, in our words.
    public var unpaired = false
    public var lastAnswer: Date?
    public var trouble: String?
    /// Since when it does not answer well.
    public var troubleSince: Date?
    /// The engine's own text, for the details only. It can hold words of a relay: never build a
    /// title, a button, or a command from it.
    public var rawReason: String

    public init(id: String, name: String, kind: Kind, version: String = "", state: State, phase: PartPhase, step: PartStep? = nil,
                started: Date? = nil, nextTry: Date? = nil, ends: Date? = nil, updated: Date? = nil,
                failed: Date? = nil, stopped: Bool = false, build: String? = nil, hasCopy: Bool = false, sent: Date? = nil, ready: Date? = nil,
                rawReason: String = "") {
        self.id = id
        self.name = name
        self.kind = kind
        self.version = version
        self.state = state
        self.phase = phase
        self.step = step
        self.started = started
        self.nextTry = nextTry
        self.ends = ends
        self.updated = updated
        self.failed = failed
        self.stopped = stopped
        self.build = build
        self.hasCopy = hasCopy
        self.sent = sent
        self.ready = ready
        self.rawReason = rawReason
    }
}

public struct PartStep: Equatable {
    public var number: Int
    public var of: Int

    public init(_ number: Int, of: Int) {
        self.number = number
        self.of = of
    }
}

/// Why a part is in its state. With the kind and the state, it decides the words of the row.
public enum PartPhase: Equatable, CaseIterable {
    case current
    /// Up to date, because the release changed nothing in this part.
    case unchanged
    /// It has not answered yet.
    case notSeen

    // It waits for another part, or it works.
    case noRelease, unchecked, queued, noRelay, behind, asked, checking, unpacking, building, installing, testing, restarting
    /// An open request goes first.
    case request

    // It did not work, or a person must do something.
    case notYet, away, error, local, off, unreadable, timeout, failed, wentBack, interrupted, unknown, ownBuild
    /// The new app is in place, and it did not restart.
    case restart
    case noGo, asRoot, notFound

    // The iPhone app.
    case locked, battery, notTrusted, noDevMode, noXcode, noXcodeGen, noSettings, noIdentity, checkingVersion, notInstalled, notChosen
    /// The app stops soon, or stopped.
    case expires, ended

    // The iPhone app through TestFlight.
    case archiving, ready, sending, appleChecks, inTestFlight, sent, appStore, noAnswer, refused, noKey, badKey, keyClosed
    case agreement, signing, badDelivery
}

/// Another Mac or iPhone on the same relays.
public struct OtherDevice: Equatable, Identifiable {
    public var id: String { name }
    public var name: String
    public var isMac: Bool
    public var version: String

    public init(name: String, isMac: Bool, version: String = "") {
        self.name = name
        self.isMac = isMac
        self.version = version
    }
}
