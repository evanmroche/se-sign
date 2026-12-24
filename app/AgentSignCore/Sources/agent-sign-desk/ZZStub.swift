import AgentSignCore

/// A stand-in until `RelayStatus.Device` reads "channel", "build", and "ends" from GET /v1/status.
/// Then delete this file, and the lines with `stub` in FleetStateTests.
extension RelayStatus.Device {
    static var stub: (channel: String, build: String, ends: Int)?
    private var mine: (channel: String, build: String, ends: Int)? { device == "iPhone" ? Self.stub : nil }
    var channel: String? { mine?.channel }
    var build: String? { mine?.build }
    var ends: Int? { mine?.ends }
}
