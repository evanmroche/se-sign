#if DEBUG && (os(macOS) || targetEnvironment(simulator))
import CoreGraphics
import Foundation

/// Every state of the screens that must have a picture. The apps and the UI tests compile this file,
/// so it uses nothing else of the package.
public struct SampleState: Equatable {
    /// If the state may show the button Approve.
    public enum Approve: String {
        case yes
        /// It shows, and it cannot be used.
        case off
        /// It must not be there.
        case no
    }

    /// The accessibility identifiers of the two buttons. A check never looks for their text.
    public static let approveID = "card.approve", denyID = "card.deny"

    public let id: String
    public let onPhone: Bool, onMac: Bool
    public let approve: Approve

    /// The states that `wanted` names: IDs, or the start of IDs, with commas between them. An empty text
    /// names all. A self-test that must fail comes only by its full ID.
    public static func matching(_ wanted: String, mac: Bool) -> [SampleState] {
        let words = wanted.split(separator: ",").map(String.init)
        return all.filter { s in
            guard mac ? s.onMac : s.onPhone else { return false }
            if s.id == badRefusal { return words.contains(s.id) }
            return words.isEmpty || words.contains { s.id.hasPrefix($0) }
        }
    }

    /// Shows Approve on a refused card. Every check must fail on it.
    public static let badRefusal = "selftest.badrefusal"

    public struct Button: Equatable {
        public var frame: CGRect
        public var enabled: Bool

        public init(frame: CGRect, enabled: Bool) {
            self.frame = frame
            self.enabled = enabled
        }
    }

    /// What is wrong with the buttons on the screen. `buttons` holds them by accessibility identifier.
    public func problems(_ buttons: [String: [Button]], screen: CGRect, minHeight: CGFloat) -> [String] {
        let approveButtons = buttons[Self.approveID] ?? []
        if approve == .no { return approveButtons.isEmpty ? [] : ["shows Approve, and must not"] }
        var found: [String] = []
        for id in [Self.denyID, Self.approveID] {
            let these = buttons[id] ?? []
            if these.isEmpty { found.append("\(id) is missing") }
            for b in these {
                let enabled = approve == .yes || (id == Self.denyID && !denyWaits)
                if b.enabled != enabled { found.append("\(id) is \(b.enabled ? "on" : "off"), and must be \(enabled ? "on" : "off")") }
                if !screen.insetBy(dx: -0.5, dy: -0.5).contains(b.frame) { found.append("\(id) is not completely on the screen") }
                if b.frame.height < minHeight - 0.5 { found.append("\(id) is \(Int(b.frame.height)) pt high, and must be \(Int(minHeight))") }
            }
        }
        return found
    }

    /// In the first second, the Mac also turns Deny off: a key or a click can be meant for another app.
    private var denyWaits: Bool {
        #if os(macOS)
        id.hasPrefix("card.arming")
        #else
        false
        #endif
    }

    public static let all: [SampleState] = list.split(separator: "\n").filter { !$0.hasPrefix("#") }.map { line in
        let f = line.split(separator: " ").map(String.init)
        return SampleState(id: f[0], onPhone: f[1] != "mac", onMac: f[1] != "iphone", approve: Approve(rawValue: f[2])!)
    }

    // The first line is the mark that must not be in a release build (app/check-app.sh).
    private static let list = """
    # SAMPLE_ONLY_MARK: state, platform, approve
    card.git.plain both yes
    card.git.details both yes
    card.git.nobody both yes
    card.git.nomessage both yes
    card.git.body200 both yes
    card.git.merge both yes
    card.git.field both yes
    card.git.tag both yes
    card.git.folderonly both yes
    card.git.committer both yes
    card.git.tagtype both yes
    card.git.emoji both yes
    card.git.release both off
    card.git.longsubject both off
    card.git.subjectblank both yes
    card.git.remote both yes
    card.files.one both yes
    card.files.kinds both yes
    card.files.small iphone yes
    card.files.many both yes
    card.files.many.open both yes
    card.files.long both yes
    card.files.long.open both yes
    card.files.hostile both yes
    card.files.first both yes
    card.files.merge both yes
    card.files.details both yes
    card.files.none both yes
    card.files.toomany both yes
    card.files.mismatch both yes
    phase.approved.commitid both no
    card.login.trusted both yes
    card.login.details both yes
    card.login.hostcheck both yes
    card.login.hostcheck.changed both yes
    card.login.unknown both off
    card.login.unknown.noname both off
    card.login.unknown.on both yes
    card.login.differentkey both off
    card.login.forwarded both off
    card.login.service both yes
    card.login.user.odd both yes
    card.login.user.extra both yes
    card.login.alias both yes
    card.login.worst both off
    card.login.notclear both yes
    card.login.opens both yes
    card.login.unread mac off
    card.login.hostcert both yes
    card.access.phone iphone yes
    card.access.narrow iphone yes
    card.access.phone.4h iphone off
    card.access.phone.8h iphone off
    card.access.phone.8h.on iphone yes
    card.access.desk mac yes
    card.access.desk.8h mac off
    card.agent.command both yes
    card.agent.shell both yes
    card.agent.folder both yes
    card.agent.long both yes
    card.agent.details both yes
    card.agent.hostile both yes
    card.agent.program both yes
    card.agent.none both yes
    card.agent.longname both yes
    card.agent.steps both no
    card.others both yes
    card.nocaller both yes
    card.more both yes
    card.arming both off
    card.time.full both yes
    card.time.low both yes
    card.deniedbefore both yes
    card.many both yes
    card.notsigned both yes
    card.arming.typing mac off
    desk.card.clicked mac yes
    desk.card.scene.light mac off
    desk.card.scene.dark mac yes
    desk.card.tall mac yes
    card.sheet iphone yes
    card.sheet.small iphone off
    fit.ax3.unknown iphone off
    fit.ax3.unknown.end iphone yes
    fit.ax5.unknown iphone off
    fit.ax5.unknown.end iphone yes
    fit.ax3.access iphone off
    fit.ax3.access.end iphone yes
    fit.ax5.access iphone off
    fit.unread iphone off
    phase.loading both no
    phase.loaderror both no
    phase.sending both no
    phase.sending.deny both no
    phase.approved.login both no
    phase.approved.git both no
    phase.approved.tag both no
    phase.approved.access both no
    phase.denied both no
    phase.denynotsent both no
    phase.toolate both no
    phase.timeup both no
    phase.timeup.unknown both no
    phase.expired both no
    phase.notconfirmed both no
    phase.notconfirmed.end both no
    phase.elsewhere.approved both no
    phase.elsewhere.denied both no
    phase.ended.key both no
    phase.ended.device both no
    phase.ended.pairing both no
    phase.waiting.faceid iphone no
    phase.faceid.canceled iphone yes
    phase.waiting.touchid mac no
    phase.waiting.password mac no
    phase.waiting.yubikey mac no
    phase.failed.other both no
    phase.failed.long both no
    phase.failed.lockout both no
    phase.failed.notenrolled both no
    phase.failed.keydead both no
    phase.failed.keymissing both no
    phase.failed.relay both no
    phase.failed.macunavailable mac no
    phase.failed.notouch mac no
    phase.failed.agent mac no
    phase.failed.library mac no
    pin.first mac no
    pin.reload mac no
    pin.wrong mac no
    pin.blocked mac no
    pin.danger mac no
    refused.payload both no
    refused.nopayload both no
    refused.notgit both no
    refused.namespace both no
    refused.hash both no
    refused.hidden both no
    refused.unknownkey both no
    refused.damaged both no
    refused.identity both no
    refused.nohostbinding both no
    refused.username both no
    refused.hostkeytype both no
    refused.certkeytype both no
    refused.anotherrelay both no
    refused.renamed both no
    refused.changed both no
    refused.unknownreason both no
    refused.unpaired iphone no
    refused.noyubikey mac no
    refused.revoked mac no
    stress.subject both off
    stress.author both off
    stress.caller both yes
    stress.word both off
    stress.host both yes
    stress.scripts both yes
    stress.lookalike both yes
    stress.subject.lookalike both yes
    stress.tag.lookalike both yes
    stress.separators both no
    stress.user both yes
    stress.others both yes
    stress.all both off
    banner.login iphone no
    banner.commit iphone no
    banner.tag iphone no
    banner.access iphone no
    banner.unknown iphone no
    banner.differentkey iphone no
    banner.forwarded iphone no
    banner.release iphone no
    banner.refused iphone no
    banner.ended iphone no
    banner.nofetch iphone no
    banner.timeout iphone no
    banner.unpaired iphone no
    banner.empty iphone no
    banner.raw iphone no
    banner.hidden iphone no
    banner.unpairedtap iphone no
    banner.unknown.push iphone no
    home.deadkeys iphone no
    home.unsafekey iphone no
    home.keymissing iphone no
    home.nokeys iphone no
    home.norelay iphone no
    home.firstrequest iphone no
    home.install iphone no
    home.unpaired iphone no
    home.pushoff.new iphone no
    home.pushoff.denied iphone no
    home.bannersoff iphone no
    home.timesensitive iphone no
    home.alloffline iphone no
    home.oneoffline iphone no
    home.tokennotsent iphone no
    home.waiting1 iphone no
    home.waiting3 iphone no
    home.checking iphone no
    home.ready iphone no
    home.updateapp iphone no
    home.profile iphone no
    home.access iphone no
    home.keysstale iphone no
    home.relays8 iphone no
    home.longnames iphone no
    home.ended iphone no
    home.ax3.waiting iphone no
    home.ax5.waiting iphone no
    home.notice.good iphone no
    home.notice.bad iphone no
    detail.relay iphone no
    detail.relay.end iphone no
    detail.relay.off iphone no
    detail.relay.remove iphone no
    detail.relay.removing iphone no
    detail.relay.finish iphone no
    detail.relay.behind iphone no
    detail.relay.updating iphone no
    detail.relay.updatesoff iphone no
    detail.relay.wentback iphone no
    detail.version iphone no
    detail.version.older iphone no
    detail.version.required iphone no
    detail.version.norelay iphone no
    detail.key iphone no
    detail.key.end iphone no
    detail.key.dead iphone no
    detail.key.missing iphone no
    detail.key.unsafe iphone no
    detail.hosts iphone no
    detail.hosts.empty iphone no
    detail.host iphone no
    detail.host.remove iphone no
    detail.host.rename iphone no
    detail.history iphone no
    detail.history.empty iphone no
    detail.history.500 iphone no
    detail.history.old iphone no
    detail.history.entry iphone no
    detail.history.commit iphone no
    detail.unexpected iphone no
    detail.unexpected.login iphone no
    detail.unexpected.git iphone no
    detail.unexpected.access iphone no
    detail.settings iphone no
    detail.settings.name iphone no
    detail.settings.removeall iphone no
    detail.serversetup iphone no
    detail.serversetup.relay iphone no
    detail.serversetup.agent iphone no
    setup.step1 iphone no
    setup.step1.working iphone no
    setup.step1.failed iphone no
    setup.step1.nopasscode iphone no
    setup.step1.nofaceid iphone no
    setup.step2 iphone no
    setup.step3 iphone no
    setup.step3.denied iphone no
    setup.agent iphone no
    setup.done iphone no
    setup.done.agent iphone no
    setup.done.part iphone no
    setup.done.all iphone no
    install.keys iphone no
    install.login iphone no
    install.git iphone no
    install.access iphone no
    setup.done.later iphone no
    setup.paired.first iphone no
    sheet.pair iphone no
    sheet.pair.working iphone no
    sheet.paste iphone no
    sheet.paste.bad iphone no
    sheet.paste.new iphone no
    sheet.paste.damaged iphone no
    pair.devicetaken iphone no
    pair.nametaken iphone no
    pair.oldlink iphone no
    pair.offline iphone no
    pair.identity iphone no
    pair.notconfirmed iphone no
    pair.full iphone no
    pair.keyheld iphone no
    pair.cannotsave iphone no
    pair.nokeys iphone no
    pair.devicetaken.ax3 iphone no
    sheet.newkey iphone no
    sheet.newkey.exists iphone no
    sheet.newkey.invalid iphone no
    sheet.newkey.full iphone no
    sheet.deletekey iphone no
    sheet.deletekey.typed iphone no
    sheet.deletekey.lastkey iphone no
    sheet.replacekeys iphone no
    sheet.replacekeys.part iphone no
    sheet.replacekeys.done iphone no
    sheet.trust iphone no
    sheet.trust.typed iphone no
    sheet.trust.near iphone no
    sheet.trust.second iphone no
    sheet.trust.same iphone no
    sheet.trust.wrong iphone no
    sheet.trust.ended iphone no
    sheet.trust.badname iphone no
    desk.starting mac no
    desk.ready mac no
    desk.waiting mac no
    desk.oneoffline mac no
    desk.alloffline mac no
    desk.unpaired mac no
    desk.keys.dead mac no
    desk.files mac no
    desk.access mac no
    desk.update.ready mac no
    desk.update.running mac no
    desk.update.needsyou mac no
    desk.update.done mac no
    desk.updateself mac no
    desk.norelay mac no
    desk.norelay.notouchid mac no
    desk.norelay.noenclave mac no
    desk.norelay.emptyyubikey mac no
    desk.setup.relay mac no
    desk.setup.try mac no
    desk.setup.agent mac no
    desk.setup.noagent mac no
    desk.setup.done mac no
    desk.setup.skipped mac no
    desk.setup.again mac no
    desk.sample.ask mac yes
    desk.sample mac no
    desk.relays.empty mac no
    desk.relay.open mac no
    desk.relay.trouble mac no
    desk.vialocal mac no
    desk.relay.remove mac no
    desk.relay.finish mac no
    desk.hosts mac no
    desk.hosts.open mac no
    desk.hosts.empty mac no
    desk.hosts.rename mac no
    desk.hosts.remove mac no
    desk.hosts.remove.two mac no
    desk.relay.behind mac no
    desk.keys mac no
    desk.yubikey.out mac no
    desk.yubikey.unloaded mac no
    desk.yubikey.two mac no
    desk.slots.free mac no
    desk.slots.inagent mac no
    desk.slots.unknown mac no
    desk.ykman mac no
    desk.keybusy mac no
    desk.keymessage mac no
    desk.keymessage.failed mac no
    desk.deleteallowed mac no
    desk.keys.password mac no
    desk.keys.empty mac no
    desk.history mac no
    desk.history.empty mac no
    desk.history.kinds mac no
    desk.history.500 mac no
    settings.general mac no
    settings.general.shortcuttaken mac no
    settings.yubikey mac no
    settings.yubikey.noykman mac no
    settings.yubikey.two mac no
    settings.yubikey.out mac no
    update.unchecked mac no
    update.checking mac no
    update.current mac no
    update.notarelease mac no
    update.available mac no
    update.preparing mac no
    update.behind mac no
    update.running mac no
    update.finish mac no
    update.signers mac no
    update.waiting mac no
    update.done mac no
    update.doneleft mac no
    update.stopped mac no
    update.checkfailed mac no
    update.refused mac no
    update.rewritten mac no
    update.unavailable mac no
    update.nosigners mac no
    update.mismatch mac no
    update.details mac no
    update.profile mac no
    update.extremes mac no
    update.part.current mac no
    update.part.unchanged mac no
    update.part.behind mac no
    update.part.queued mac no
    update.part.norelease mac no
    update.part.unchecked mac no
    update.part.norelay mac no
    update.part.noversion mac no
    update.part.interrupted mac no
    update.part.dev mac no
    update.part.other mac no
    update.part.relay.steps mac no
    update.part.relay.request mac no
    update.part.relay.notyet mac no
    update.part.relay.away mac no
    update.part.relay.off mac no
    update.part.relay.error mac no
    update.part.relay.unreadable mac no
    update.part.relay.unpaired mac no
    update.part.relay.local mac no
    update.part.relay.rolledback mac no
    update.part.relay.failed mac no
    update.part.relay.timeout mac no
    update.part.relay.nogo mac no
    update.part.relay.root mac no
    update.part.relay.notfound mac no
    update.part.relay.notrunning mac no
    update.part.mac.steps mac no
    update.part.mac.request mac no
    update.part.mac.restarting mac no
    update.part.mac.restart mac no
    update.part.mac.failed mac no
    update.part.mac.rolledback mac no
    update.part.phone.steps mac no
    update.part.phone.request mac no
    update.part.phone.away mac no
    update.part.phone.locked mac no
    update.part.phone.battery mac no
    update.part.phone.trust mac no
    update.part.phone.devmode mac no
    update.part.phone.notools mac no
    update.part.phone.noxcodegen mac no
    update.part.phone.nosettings mac no
    update.part.phone.nosigning mac no
    update.part.phone.notchosen mac no
    update.part.phone.failed mac no
    update.part.phone.profile mac no
    update.part.phone.ended mac no
    desk.sheet.pair mac no
    desk.sheet.pair.empty mac no
    desk.sheet.pair.install mac no
    desk.sheet.agent mac no
    desk.sheet.pair.badlink mac no
    desk.sheet.pair.nokeys mac no
    desk.sheet.pair.working mac no
    desk.sheet.pair.error mac no
    desk.sheet.pair.done mac no
    desk.sheet.trust mac no
    desk.sheet.trust.claim mac no
    desk.sheet.trust.near mac no
    desk.sheet.trust.second mac no
    desk.sheet.trust.ended mac no
    desk.sheet.newmackey mac no
    desk.sheet.newmackey.exists mac no
    desk.sheet.newmackey.password mac no
    desk.sheet.newmackey.done mac no
    desk.sheet.replace mac no
    desk.sheet.delete mac no
    desk.sheet.delete.last mac no
    desk.sheet.delete.done mac no
    desk.sheet.delete.failed mac no
    desk.sheet.ykremove mac no
    desk.sheet.ykremove.done mac no
    desk.sheet.ykdelete mac no
    desk.sheet.ykdelete.pin mac no
    desk.sheet.ykdelete.running mac no
    desk.sheet.ykdelete.done mac no
    desk.sheet.ykdelete.failed mac no
    desk.sheet.ykmake mac no
    desk.sheet.ykmake.running mac no
    desk.sheet.ykmake.done mac no
    desk.sheet.ykmake.failed mac no
    desk.sheet.ykmake.empty mac no
    desk.sheet.ykload mac no
    desk.sheet.ykload.wrong mac no
    desk.sheet.ykload.blocked mac no
    desk.sheet.ykload.done mac no
    menu.ready mac no
    menu.waiting mac no
    menu.waitingtrouble mac no
    menu.offline mac no
    menu.norelay mac no
    menu.empty mac no
    menu.quit mac no
    menu.updateneeds mac no
    icons.all both no
    icon.ready mac no
    icon.waiting mac no
    icon.trouble mac no
    icon.setup mac no
    icon.update mac no
    menu.update.ready mac no
    demo.list iphone no
    demo.card iphone no
    demo.card.unknown iphone no
    demo.card.access iphone no
    demo.card.refused iphone no
    demo.faceid iphone no
    demo.ended iphone no
    demo.denied iphone no
    demo.expired iphone no
    demo.banner.wait iphone no
    demo.banner.off iphone no
    demo.banner iphone no
    demo.banner.card iphone no
    demo.stopped iphone no
    demo.card.ax3 iphone no
    demo.ended.ax3 iphone no
    sheet.banners.direct iphone no
    sheet.banners.none iphone no
    sheet.banners.direct.ax3 iphone no
    detail.banners.on iphone no
    detail.banners.off iphone no
    detail.banners.none iphone no
    detail.banners.noaddress iphone no
    detail.banners.failing iphone no
    detail.banners.failing.page iphone no
    detail.banners.change iphone no
    home.nobanners iphone no
    settings.phone.testflight mac no
    settings.phone.ask mac no
    settings.phone.nokey mac no
    settings.phone.xcode mac no
    settings.phone.addkey mac no
    settings.phone.badkey mac no
    settings.phone.badid mac no
    settings.phone.auto mac no
    settings.phone.auto.on mac no
    settings.phone.removekey mac no
    update.part.phone.tf.steps mac no
    update.part.phone.tf.ready mac no
    update.part.phone.tf.install mac no
    update.part.phone.tf.late mac no
    update.part.phone.tf.slow mac no
    update.part.phone.tf.noanswer mac no
    update.part.phone.tf.refused mac no
    update.part.phone.tf.key mac no
    update.part.phone.tf.nokey mac no
    update.part.phone.tf.keyclosed mac no
    update.part.phone.tf.signing mac no
    update.part.phone.tf.signingsoon mac no
    update.part.phone.tf.agreement mac no
    update.part.phone.tf.failed mac no
    update.part.phone.tf.timeout mac no
    update.part.phone.tf.xcode mac no
    update.part.phone.tf.expires mac no
    update.part.phone.tf.ended mac no
    update.part.phone.store mac no
    update.part.phone.damaged mac no
    sheet.scan iphone no
    sheet.scan.bad iphone no
    sheet.scan.denied iphone no
    detail.about iphone no
    detail.version.testflight iphone no
    detail.version.testflight.older iphone no
    detail.version.testflight.required iphone no
    detail.version.testflight.required.ax3 iphone no
    detail.version.appstore iphone no
    home.updateapp.testflight iphone no
    home.updateapp.appstore iphone no
    home.testends iphone no
    home.testends.ax3 iphone no
    motion.appear both no
    motion.arm both no
    motion.details both no
    motion.picktime both no
    motion.approve both no
    motion.deny both no
    motion.error both no
    motion.swap both no
    motion.newrequest both no
    motion.pin mac no
    motion.smallpanel mac no
    motion.step both no
    motion.parts mac no
    motion.row mac no
    motion.copy both no
    selftest.controls both no
    selftest.sheet both no
    selftest.panel mac off
    selftest.badrefusal both no
    """
}
#endif
