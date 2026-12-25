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
            (.oldLink, "This link was used already, or is older than 10 minutes. Run this on your server for a new code:", "sudo agent-sign pair", .scan, "Scan the code"),
            (.notReached, "Cannot reach build-vm. Is Tailscale or the VPN on?", nil, .tryAgain, "Try again"),
            (.relay(.noAnswer(after: 15)), "Cannot reach build-vm. Is Tailscale or the VPN on?", nil, .tryAgain, "Try again"),
            (.full, "build-vm has 4 devices already. To see them and remove one, run this on build-vm:", "sudo agent-sign devices", .close, "Close"),
            (.keyHeld("login"), "Another device on build-vm already has this key. To see it and remove it, run this on build-vm:", "sudo agent-sign devices", .close, "Close"),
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
        XCTAssertTrue(problem(.oldLink, .mac).words.fact.hasSuffix("for a new link:"))
        XCTAssertEqual(problem(.oldLink, .mac).step, .close, "the Mac has no scanner")
    }

    /// A proxy on the way can have paired its own keys. Then every device must go.
    func testAPairingThatWasNotConfirmed() {
        let p = problem(.notConfirmed)
        XCTAssertEqual(p.alarm?.tone, .danger)
        XCTAssertEqual(p.alarm?.fact, "The pairing was not confirmed")
        XCTAssertEqual(p.alarm?.command, "sudo agent-sign unpair")
        XCTAssertNil(p.restart, "every device must go first")
        XCTAssertEqual(p.step, .close, "the same link must not go out again")
    }

    /// Another computer answered. The way out and a new start are two things, and the first has no command.
    func testAnAnswerFromAnotherComputer() {
        let p = problem(.wrongRelay)
        XCTAssertEqual(p.alarm?.fact, "Another computer answered, not build-vm")
        XCTAssertNil(p.alarm?.command)
        XCTAssertEqual(p.step, .close)
        XCTAssertEqual(p.restart?.fact, "Start again on the server")
        XCTAssertEqual(p.restart?.command, "sudo agent-sign pair")
    }

    /// After a call the owner must look for a strange device. With no call, or with a command that shows
    /// or removes all of them, there is nothing more to say.
    func testWhoMustLookForAStrangeDevice() {
        for t in [PairTrouble.oldLink, .deviceTaken, .notReached, .wrongRelay, .cannotSave, .relay(.offline), .other("x")] {
            XCTAssertTrue(problem(t).mayHaveArrived, "\(t)")
        }
        for t in [PairTrouble.noKeys, .badDeviceName, .nameTaken(relay: "a", rk: "b"), .full, .keyHeld("x"), .notConfirmed, .badLink] {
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
