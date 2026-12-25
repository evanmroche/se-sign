#if os(macOS)
import AgentSignCore
import SwiftUI

/// The raw reason of one part, or of the last check. The only place where such a text shows.
struct UpdateDetails: Identifiable, Equatable {
    let id: String
    let title: String
    let text: String
    /// The relay whose program can change the rows. Nil: this Mac wrote them.
    let relay: String?
    let rows: [Fact]

    struct Fact: Equatable {
        var label: String
        var value: String
        var mono = false
    }

    /// `part`: nil for the line at the top of the page.
    init(_ part: PartSnapshot?, _ fleet: FleetSnapshot, _ time: ListTime) {
        guard let part else {
            let line = FleetText.line(fleet, time)
            (id, title, text, relay) = ("", "Details for this Mac", line.sentence, nil)
            rows = [Fact(label: "Reason", value: fleet.rawProblem, mono: true)]
            return
        }
        let row = FleetText.row(part, in: fleet, time), name = part.kind == .mac ? "this Mac" : FleetText.name(part)
        id = part.id
        title = "Details for \(name)"
        let state = row.state.hasSuffix(".") ? row.state : row.state + "."
        let help = part.phase == .refused ? " Is this version in the App Store already? Then make a new patch release." : ""
        text = state + (part.failed.map { " \(time.day($0)), \(time.clock($0))." } ?? "") + help
        relay = part.kind == .relay ? part.name : nil
        rows = [Fact(label: "Reason", value: part.rawReason, mono: true), Fact(label: "State", value: part.state.word),
                Fact(label: "Version", value: FleetText.version(part.version))].filter { !$0.value.isEmpty }
    }

    var copy: String {
        let intro = relay.map { ["\(CardText.claimsTitle), from \($0):"] } ?? []
        return ([title, text] + intro + rows.map { "\($0.label): \($0.value)" }).joined(separator: "\n")
    }
}

private extension PartSnapshot.State {
    var word: String {
        switch self {
        case .current: return "up to date"
        case .waiting: return "waiting"
        case .updating: return "updating"
        case .failed: return "failed"
        case .needsYou: return "needs you"
        }
    }
}

struct UpdateDetailsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var open: Set<String> = []
    let details: UpdateDetails

    var body: some View {
        DeskSheet(details.title, details.text) {
            if let relay = details.relay {
                ClaimGroup(details.rows.compactMap { r in Claim(r.value).map { ClaimRow(r.label, $0, mono: r.mono) } }, relay: relay,
                           isOpen: { open.contains($0.label) }, showAll: { open.insert($0.label) })
            } else {
                FactGroup(details.rows.map { CheckedRow($0.label, $0.value, mono: $0.mono) }, isOpen: { open.contains($0.label) }, showAll: { open.insert($0.label) })
            }
            SheetFooter {
                Button("Copy") { DeskPasteboard.copy(details.copy) }
                Button("Done") { dismiss() }.mainButton()
            }
        }
        .onExitCommand { dismiss() }
    }
}

/// The buttons of a sheet, at its trailing edge.
struct SheetFooter<Buttons: View>: View {
    @ViewBuilder let buttons: Buttons

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            Spacer(minLength: 0)
            buttons
        }
    }
}
#endif
