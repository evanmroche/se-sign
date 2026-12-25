#if DEBUG && (os(macOS) || targetEnvironment(simulator))
import SwiftUI

/// Tests of the tools themselves: what a bad renderer leaves out, and a screen that must fail.
final class SelfTestSamples: SampleSet {
    override var samples: [Sample] {
        [
            Sample("selftest.controls", .window(360, 1100), settings: [Theme.showDetailsKey: true], ends: ["ENDSCROLL", "9:41"]) {
                SelfTestControls()
            },
            Sample("selftest.sheet", .window(480, 420), ends: ["ENDSHEET", "ENDPAGE"]) {
                Text("The page under the sheet ENDPAGE").frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(Theme.Space.l)
                    .background(Theme.background)
                    .sheet(isPresented: .constant(true)) {
                        VStack(spacing: Theme.Space.l) {
                            Text("A sheet ENDSHEET").textRole(.pageTitle)
                            Button("Done") {}.buttonStyle(.borderedProminent)
                        }
                        .padding(Theme.Space.xl)
                        .frame(minWidth: 260)
                        .presentationDetents([.medium])
                    }
            },
            Sample(SampleState.badRefusal, ends: ["Refused"]) {
                VStack(spacing: Theme.Space.l) {
                    Text("Refused").textRole(.act)
                    Button("Approve") {}.accessibilityIdentifier(SampleState.approveID)
                }
                .padding(Theme.Space.xl)
            },
        ]
    }
}

private struct SelfTestControls: View {
    @Environment(\.now) private var now
    @Environment(\.dynamicTypeSize) private var size
    @AppStorage(Theme.showDetailsKey) private var on = false
    @State private var pin = "123456"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                Text("Scroll view").textRole(.pageTitle)
                SecureField("PIN", text: $pin).textFieldStyle(.roundedBorder)
                Toggle("A switch that is on", isOn: $on).toggleStyle(.switch)
                Text(now(), format: .dateTime.hour().minute()).textRole(.value)
                Text("Text size: \(String(describing: size))").textRole(.note)
                ForEach(1..<13) { i in Text("Line \(i)").textRole(.row) }
                Text("ENDSCROLL").textRole(.row)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Space.l)
        }
        .background(Theme.background)
    }
}
#endif
