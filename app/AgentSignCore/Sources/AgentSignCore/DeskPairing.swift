#if os(macOS)
import Foundation

public extension Relay {
    /// The relay with its local URL as its only URL.
    var localOnly: Relay {
        var only = self
        if let l = localURL { only.url = l }
        only.localURL = nil
        return only
    }
}

/// Pairing this Mac with a relay. The command line and the window use the same steps.
public extension DeskKeyManager {
    struct Paired: Equatable, Sendable {
        public var relay: Relay
        /// Every key of this Mac, as the relay has it.
        public var keys: [DeskStore.DeskKey]
        /// What the owner should know, such as a relay that needs a newer app.
        public var notice: String?

        public init(relay: Relay, keys: [DeskStore.DeskKey], notice: String? = nil) {
            self.relay = relay
            self.keys = keys
            self.notice = notice
        }
    }

    /// Calls the relay through its local URL only. Returns nil when the relay works and proves its
    /// key there, or the reason it does not.
    func probeLocal(_ relay: Relay) async throws -> String? {
        guard relay.localURL != nil else { return "no local URL" }
        return await RelayClient(relay: relay.localOnly, signer: try transport(), session: session).problem()
    }

    /// Pairs with the relay of a link: the YubiKey keys in the agent (`yubikey`), the Mac's own
    /// keys (`enclave`), which are made when they are missing, and every key from before.
    /// `say` gets one line for each step, for the command line.
    ///
    /// A pairing that fails destroys the key files that it made, so no key file is left without an
    /// entry in keys.json. A key file from before stays.
    func pair(_ link: PairingLink, device typed: String, enclave: Bool = true, yubikey: Bool = true,
              say: (String) -> Void = { _ in }) async throws -> Paired {
        guard let device = DeviceName.typed(typed) else { throw PairError(.badDeviceName, DeviceName.refusal) }
        // Before any key is made and before the one-time code goes out.
        // A keys.json that cannot be read stops the pairing: it must not be replaced with less.
        let existing: [DeskStore.DeskKey]
        do {
            try refuseName(link.name, rk: link.relay.rk, paired: try store.relaysForWrite())
            existing = try store.keysForWrite()
        } catch { throw pairError(error, link.name) }

        var stored: [DeskStore.DeskKey] = []
        if yubikey {
            for (name, id) in agentYubiKeys().sorted(by: { $0.key < $1.key }) {
                guard let k = try? SSHPublicKey(blob: id.blob) else { continue }
                stored.append(.init(name: name, line: k.line(comment: "yubikey-\(name)"), source: .agent))
                say("key \(name): \(k.fingerprint) (YubiKey, \(id.comment))")
            }
            if stored.isEmpty { say("no YubiKey keys in the agent (plug it in, then add it with ssh-add -s <PKCS#11 library>)") }
        }
        // The key files that this run made. A file that existed before is never in this list.
        var made: [String] = []
        if enclave {
            for name in ["mac-git", "mac-login"] {
                do {
                    // makeEnclaveKey refuses when the key file exists but keys.json lacks the key.
                    let k: DeskStore.DeskKey
                    if let old = existing.first(where: { $0.name == name && $0.isEnclave }) {
                        k = old
                    } else {
                        k = try makeEnclaveKey(name)
                        made.append(name)
                    }
                    stored.append(k)
                    say("key \(name): \((try? SSHPublicKey(line: k.line))?.fingerprint ?? "?") (Mac Secure Enclave, \(k.protectionText))")
                } catch {
                    say("key \(name): not made (\(error))")
                }
            }
        }
        // Keys added since an earlier pairing (key new, key add) stay: every relay gets the same set.
        for k in existing where !stored.contains(where: { $0.name == k.name || $0.blob == k.blob }) {
            stored.append(k)
            say("key \(k.name): kept from keys.json")
        }
        do {
            let paired = try await send(link, device: device, stored: stored, existing: existing, say: say)
            // keys.json holds the new key files now: from here on, they stay.
            for name in made { store.log(.madeKey, name) }
            store.log(.paired, link.name)
            // The window and the menu show this name.
            try? store.setDevice(device)
            return paired
        } catch {
            for name in made {
                do {
                    try store.destroyEnclaveKey(name)
                    say("key \(name): deleted again, the pairing failed")
                } catch {
                    say("key \(name): could not delete \(store.enclaveURL(name).path) (\(error)). Delete it by hand before you pair again.")
                }
            }
            throw pairError(error, link.name)
        }
    }

    private func send(_ link: PairingLink, device: String, stored: [DeskStore.DeskKey], existing: [DeskStore.DeskKey],
                      say: (String) -> Void) async throws -> Paired {
        guard !stored.isEmpty else {
            throw PairError(.noKeys, "no keys to pair: plug in the YubiKey, or let the Mac make its own (omit --no-enclave)")
        }
        // The keys that this run adds to keys.json: the agent's YubiKey keys and the new Mac keys.
        // The others came from keys.json, and the merge below reads them again under the lock.
        let added = stored.filter { k in !existing.contains { $0.name == k.name && $0.blob == k.blob } }
        let keys = Dictionary(uniqueKeysWithValues: stored.map { ($0.name, $0.line) })
        let t = try transport()
        guard let point = t.publicPoint else { throw KeyError("This Mac has no transport key.") }
        var relay = link.relay
        relay.device = device
        // A link without local= keeps the address that `agent-sign-desk local` set before.
        relay.localURL = link.local ?? store.relays.first { $0.rk == relay.rk }?.localURL
        func call(_ r: Relay) async throws -> RelayClient.PairResult {
            try await RelayClient(relay: r, signer: t, session: session)
                .pair(code: link.code, device: device, apnsToken: "", apnsEnv: "development", keys: keys, transportKey: point)
        }
        // The one-time code goes over the main URL. The local URL gets it only after the relay
        // proved there, with its signature, that it owns that port: the code is sent once, and
        // a retry after a lost answer would fail anyway.
        let res: RelayClient.PairResult
        do {
            res = try await call(relay)
        } catch let e as RelayError where e.unreachable && relay.localURL != nil {
            guard await RelayClient(relay: relay.localOnly, signer: t, session: session).provesKey() else { throw e }
            say("\(relay.url.host ?? "the main URL") cannot be reached: pairing through \(relay.localURL!.absoluteString)")
            res = try await call(relay.localOnly)
        }
        if let notice = res.updateNotice { say(notice) }
        guard res.rk == relay.rk else { throw PairError(.wrongRelay, "the relay answered with another identity") }
        // The local URL stays only when the relay answers through it with its signature.
        if let local = relay.localURL, let why = try await probeLocal(relay) {
            say("local URL \(local.absoluteString) not kept: \(why)")
            relay.localURL = nil
        }
        do {
            try store.updateRelays { now in
                // Again under the lock: another pairing may have ended meanwhile.
                try refuseName(relay.name, rk: relay.rk, paired: now)
                return now.filter { $0.rk != relay.rk } + [relay]
            }
        } catch {
            // The relay holds this device already.
            await store.undoPairing(RelayClient(relay: relay, signer: t, session: session, useLocal: true))
            throw error
        }
        // Under the lock, keys.json as it is now: a key that the window added meanwhile stays, and
        // a key that the window deleted meanwhile stays deleted. Only this run's keys are added;
        // each replaces a key with the same name or blob.
        let merged = try store.updateKeys { now in added + now.filter { k in !added.contains { $0.name == k.name || $0.blob == k.blob } } }
        try? store.updateData { $0.relays[relay.rk] = RelayRecord(lastAnswer: Date(), sentKeys: keys) }
        return Paired(relay: relay, keys: merged, notice: res.updateNotice)
    }

    /// After a pairing: the other relays get the same key set, and so does this one when keys.json
    /// changed during the pairing. nil: there is nothing to send.
    func syncAfter(_ p: Paired) async -> SyncReport? {
        let lines = Dictionary(p.keys.map { ($0.name, $0.line) }, uniquingKeysWith: { $1 })
        guard store.relays.count > 1 || store.data.relays[p.relay.rk]?.sentKeys != lines else { return nil }
        return await sync()
    }

    private func refuseName(_ name: String, rk: String, paired: [Relay]) throws {
        guard let r = DeskKeyRules.pairingRefusal(name: name, rk: rk, paired: paired) else { return }
        throw PairError(.nameTaken(relay: name, rk: paired.first { $0.name == name && $0.rk != rk }?.rk ?? ""), r.description)
    }

    private func pairError(_ error: Error, _ relay: String) -> PairError {
        error as? PairError ?? PairError(PairTrouble(error, relay: relay), "\(error)")
    }
}
#endif
