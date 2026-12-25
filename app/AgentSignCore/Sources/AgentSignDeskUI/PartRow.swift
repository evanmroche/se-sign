#if os(macOS)
import AgentSignCore
import SwiftUI

/// One part of the system on the page Updates. Open, it says the one next step, or its facts.
struct PartRow: View {
    let part: PartSnapshot
    let row: FleetText.Row
    let time: ListTime
    let run: (FleetButton) -> Void

    var body: some View {
        let version = FleetText.version(part.version)
        OpenRow(DeskNavigation.partRow(part.id), copies: row.command ?? version) { _ in
            HStack(alignment: .top, spacing: Theme.Size.leadGap) {
                besideTwoLines { if let level = StatusMark.Level(row.tone) { StatusMark(level) } }
                VStack(alignment: .leading, spacing: 1) {
                    NameText(FleetText.name(part)).textRole(.row)
                    NameText(row.state).textRole(.note)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                besideTwoLines { Text(verbatim: version).textRole(.note).monospacedDigit().lineLimit(1).fixedSize() }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: FleetText.spoken(part, row)))
        } facts: {
            if row.sentence != nil || !row.buttons.isEmpty { step } else { facts }
        }
    }

    /// In the middle of the name and one line of state, also when the state has more lines.
    private func besideTwoLines<V: View>(@ViewBuilder _ content: () -> V) -> some View {
        ZStack {
            VStack(spacing: 1) {
                Text(verbatim: "X").textRole(.row)
                Text(verbatim: "X").textRole(.note)
            }
            .frame(width: 0)
            .hidden()
            content()
        }
    }

    private var step: some View {
        VStack(alignment: .leading, spacing: Theme.Size.leadGap) {
            if let sentence = row.sentence { NameText(sentence).textRole(.value) }
            if let command = row.command { CommandRow(command, name: "the command for \(FleetText.name(part))") }
            if let note = row.note { NameText(note).textRole(.note) }
            if !row.buttons.isEmpty {
                HStack(spacing: Theme.Space.s) {
                    ForEach(row.buttons, id: \.title) { b in Button(b.title) { run(b) } }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.trailing, Theme.rowPadding.trailing)
        .padding(.bottom, Theme.Space.m)
    }

    @ViewBuilder private var facts: some View {
        let isAway = part.trouble != nil && part.phase == .away, version = ReleaseVersion(part.version)
        if part.state == .updating, part.phase != .restarting {
            if let at = part.started { OpenFact("Started", "\(time.day(at)), \(time.clock(at))") }
            if let build = part.build { OpenFact("Build", build) }
        } else if !isAway || part.state == .current {
            OpenFact("Version", part.version.isEmpty ? "Not known" : FleetText.version(part.version))
            if let commit = version?.commit { OpenFact("Commit", commit, mono: true, copies: true) }
            if let at = part.updated { OpenFact("Updated", "\(time.day(at)), \(time.clock(at))") }
        }
        if part.state != .updating, let at = part.lastAnswer { OpenFact("Last answer", "\(time.day(at)), \(time.clock(at))") }
        if isAway, let why = part.trouble { OpenFact("Reason", why) }
    }
}
#endif
