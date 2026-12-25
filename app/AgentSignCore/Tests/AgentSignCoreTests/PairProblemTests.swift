import Foundation
import XCTest
@testable import AgentSignCore

/// What the owner reads when a pairing did not work.
final class PairProblemTests: XCTestCase {
    private func problem(_ t: PairTrouble, device: String = "iPhone", _ w: DeviceWords = .iPhone) -> PairProblem {
        PairProblem(PairError(t, "raw text"), relay: "build-vm", device: device, w)
    }

    func testEachReasonHasItsNextStep() {
        let rows: [(PairTrouble, String, String?, PairProblem.Step, String)] = [
            (.deviceTaken, "build-vm already has a device named iPhone. Type another name, or remove the old one on build-vm:", "sudo agent-sign unpair 'iPhone'",
             .tryAgain, "Pair"),
            (.nameTaken(relay: "build-vm", rk: "r1"), "You already paired another relay named build-vm. Remove that one first if this one replaces it.", nil,
             .showRelay("r1"), "Show it"),
            (.oldLink, "This link was used already, or is older than 10 minutes. Run this again and scan the new code:", "sudo agent-sign pair", .close, "Close"),
            (.notReached, "Cannot reach build-vm. Is Tailscale or the VPN on?", nil, .tryAgain, "Try again"),
            (.relay(.noAnswer(after: 15)), "Cannot reach build-vm. Is Tailscale or the VPN on?", nil, .tryAgain, "Try again"),
            (.wrongRelay, "The answer is not from build-vm. Do not pair. Run this again on the server:", "sudo agent-sign pair", .close, "Close"),
            (.full, "build-vm has 4 devices already. To see them and remove one, run this on build-vm:", "sudo agent-sign devices", .close, "Close"),
            (.keyHeld("login"), "Another device on build-vm already has this key. Remove it there first.", nil, .close, "Close"),
            (.cannotSave, "build-vm could not save the pairing. Check its disk.", nil, .tryAgain, "Try again"),
            (.noKeys, "raw text.", nil, .tryAgain, "Try again"),
        ]
        for (trouble, fact, command, step, button) in rows {
            let p = problem(trouble)
            XCTAssertEqual(p.words.fact, fact)
            XCTAssertEqual(p.words.command, command, fact)
            XCTAssertEqual(p.step, step, fact)
            XCTAssertEqual(p.button, button, fact)
            XCTAssertEqual(p.words.tone, .danger)
        }
        XCTAssertTrue(problem(.oldLink, .mac).words.fact.hasSuffix("Run this again and paste the new link:"))
    }

    /// A proxy on the way can have paired its own keys. Then every device must go.
    func testAPairingThatWasNotConfirmed() {
        let p = problem(.notConfirmed)
        XCTAssertTrue(p.words.fact.hasPrefix("The pairing was not confirmed. "))
        XCTAssertEqual(p.words.command, "sudo agent-sign unpair")
        XCTAssertEqual(p.step, .close, "the same link must not go out again")
    }

    /// After a call the owner must look for a strange device. With no call, or with a command that shows
    /// or removes all of them, there is nothing more to say.
    func testWhoMustLookForAStrangeDevice() {
        for t in [PairTrouble.oldLink, .deviceTaken, .notReached, .wrongRelay, .cannotSave, .keyHeld("x"), .relay(.offline), .other("x")] {
            XCTAssertTrue(problem(t).mayHaveArrived, "\(t)")
        }
        for t in [PairTrouble.noKeys, .badDeviceName, .nameTaken(relay: "a", rk: "b"), .full, .notConfirmed, .badLink] {
            XCTAssertFalse(problem(t).mayHaveArrived, "\(t)")
        }
    }

    func testOnlyTheIPhoneOpensTheSettingsForTheLocalNetwork() {
        XCTAssertTrue(problem(.relay(.localNetworkBlocked)).canOpenSettings)
        XCTAssertTrue(problem(.relay(.maybeLocalNetwork)).canOpenSettings)
        XCTAssertFalse(problem(.relay(.offline)).canOpenSettings)
        XCTAssertFalse(problem(.relay(.localNetworkBlocked), .mac).canOpenSettings)
    }

    /// The command goes into a shell, so the name must not end its own quotes.
    func testTheNameInTheCommandStaysOneWord() {
        XCTAssertEqual(problem(.deviceTaken, device: "Ann's iPhone").words.command, "sudo agent-sign unpair 'Ann'\\''s iPhone'")
    }

    func testTheAddressShowsItsHostAndPort() {
        func address(_ s: String) -> String { PairProblem.address(URL(string: s)!) }
        XCTAssertEqual(address("https://signer.example.com"), "signer.example.com")
        XCTAssertEqual(address("https://signer.example.com:8443/base/"), "signer.example.com:8443/base")
        XCTAssertEqual(address("http://signer.example.com"), "http://signer.example.com")
    }

    /// The camera reads any code. Only a pairing link opens something.
    func testTheScannerTakesOnlyAPairingLink() throws {
        let good = PairingLinkTests().link(url: "https://signer.example.com")
        guard case .link(let link) = Scanned(good) else { return XCTFail("the link was not taken") }
        XCTAssertEqual(link.name, "vm")
        let others = ["", " ", "4711", "https://example.com", "https://signer.example.com/pair?v=1", "http://agentsign/pair", "agentsign://", "agentsign://pair",
                      "agentsign://unpair?v=1", "agentsign:pair?v=1", "WIFI:T:WPA;S=home;P=x;;", "BEGIN:VCARD\nEND:VCARD", "mailto:a@example.com",
                      "tel:+491234", "javascript:alert(1)", "otpauth://totp/x?secret=y", "file:///etc/passwd", "ssh://root@example.com",
                      good.replacingOccurrences(of: "agentsign:", with: "otherapp:"), good.replacingOccurrences(of: "https:", with: "http:"),
                      good.replacingOccurrences(of: "code=", with: "cod="), String(repeating: "x", count: 5000)]
        for text in others {
            XCTAssertEqual(Scanned(text), .no("This is not an Agent Sign pairing code."), text)
        }
        XCTAssertEqual(Scanned(good.replacingOccurrences(of: "v=1", with: "v=2")), .no("This link needs a newer Agent Sign. Update the app."))
    }
}
