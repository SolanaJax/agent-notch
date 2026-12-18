import AgentNotchCore
import Foundation

/// What a new service reads back from `store` at launch.
@MainActor private func restoredUsage(_ plugin: any ProviderPlugin, store: URL, off: Set<String>, now: Date) -> [String: LiveUsage] {
    let done = DispatchSemaphore(value: 0)
    let result = UsageBox()
    Task.detached {
        let service = LiveUsageService(plugins: [plugin], storeDirectory: store, requestsOff: UsageRequestsOff(off))
        await service.restore(now: now)
        result.value = await service.current()
        done.signal()
    }
    done.wait()
    return result.value
}

/// A round started and left running, to be waited for.
@MainActor private func roundInBackground(_ service: LiveUsageService, _ accounts: [ProviderAccount], now: Date) -> DispatchSemaphore {
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        _ = await service.refreshIfNeeded(accounts: accounts, interval: 300, now: now)
        done.signal()
    }
    return done
}

@MainActor private func currentUsage(_ service: LiveUsageService) -> [String: LiveUsage] {
    let done = DispatchSemaphore(value: 0)
    let result = UsageBox()
    Task.detached {
        result.value = await service.current()
        done.signal()
    }
    done.wait()
    return result.value
}

/// A provider whose usage request is off: no credential read, no request, no meters
/// kept, and every credential copy deleted.
@MainActor func runUsageOffChecks() {
    let start = date("2026-12-01T09:00:00Z")
    let a = stubLogin("/a"), b = stubLogin("/b")
    let offNote = "usage request off"

    // Off from the start.
    let neverLogins = StubLogins()
    let neverService = LiveUsageService(plugins: [LoginStub(id: "stub", logins: neverLogins)], storeDirectory: nil, requestsOff: UsageRequestsOff(["stub"]))
    let never = usageRound(neverService, [a, b], now: start)["stub"]
    let noneRead = neverLogins.credentialReads("/a") == 0 && neverLogins.credentialReads("/b") == 0 && neverLogins.revisionReadCount() == 0
    let noneAsked = neverLogins.fetchCount("/a") == 0 && neverLogins.fetchCount("/b") == 0
    expect(noneRead && noneAsked, "With the usage request off, no credential is read, nothing is asked about where it is kept, and no request goes out")
    expect(never?.gauges.isEmpty == true && never?.note == offNote, "The card then says where limits come from instead")
    expect(neverLogins.discardCount("stub") == 1, "Every kept credential copy is deleted")
    _ = usageRound(neverService, [a, b], now: start.addingTimeInterval(600))
    expect(neverLogins.discardCount("stub") == 2 && neverLogins.credentialReads("/a") == 0, "Every round while it is off deletes whatever copies there are, and still nothing is read")

    // With no login found at all, as before the first scan or with every login hidden.
    let noLogins = StubLogins()
    let noLoginService = LiveUsageService(plugins: [LoginStub(id: "stub", logins: noLogins)], storeDirectory: nil, requestsOff: UsageRequestsOff(["stub"]))
    _ = usageRound(noLoginService, [], now: start)
    expect(noLogins.discardCount("stub") == 1, "The copies are deleted whichever logins the scan found, also none")

    // Turned off after meters were read, then on again.
    let flipLogins = StubLogins()
    flipLogins.setRevision("/a", "1")
    flipLogins.setRevision("/b", "1")
    let flipOff = UsageRequestsOff()
    let flipService = LiveUsageService(plugins: [LoginStub(id: "stub", logins: flipLogins)], storeDirectory: nil, requestsOff: flipOff)
    let on = usageRound(flipService, [a, b], now: start)["stub"]
    expect(on?.gauges.count == 2 && flipLogins.discardCount("stub") == 0, "With the usage request on, logins are asked and no copy is deleted")
    flipOff.current = ["stub"]
    // Only one login is found this round: the other was hidden meanwhile.
    let off = usageRound(flipService, [a], now: start.addingTimeInterval(60))["stub"]
    expect(off?.gauges.isEmpty == true && off?.note == offNote && off?.fetchedAt == nil, "Turning it off drops the meters it had read, a hidden login's too")
    expect(flipLogins.fetchCount("/a") == 1 && flipLogins.discardCount("stub") == 1, "And deletes the copies, with no further request")
    flipOff.current = []
    let back = usageRound(flipService, [a, b], now: start.addingTimeInterval(120))["stub"]
    let askedAgain = flipLogins.fetchCount("/a") == 2 && flipLogins.fetchCount("/b") == 2
    let readAgain = flipLogins.credentialReads("/a") == 2 && flipLogins.credentialReads("/b") == 2
    expect(back?.gauges.count == 2 && back?.note == nil && askedAgain, "Turned on again, every login is asked at once")
    expect(readAgain, "With its credential read again: a token held before, also a hidden login's, was forgotten")
    flipOff.current = ["stub"]
    _ = usageRound(flipService, [a, b], now: start.addingTimeInterval(180))
    expect(flipLogins.discardCount("stub") == 2, "Off a second time, the copies made in between are deleted too")
    _ = usageRound(flipService, [a, b], now: start.addingTimeInterval(240))
    flipOff.current = []
    _ = usageRound(flipService, [a, b], now: start.addingTimeInterval(300))
    _ = usageRound(flipService, [a, b], now: start.addingTimeInterval(360))
    expect(flipLogins.discardCount("stub") == 3, "And none is deleted while it is on")

    // Another provider beside it is asked as before.
    let besideLogins = StubLogins()
    let besideService = LiveUsageService(plugins: [LoginStub(id: "one", logins: besideLogins), LoginStub(id: "two", logins: besideLogins)], storeDirectory: nil, requestsOff: UsageRequestsOff(["one"]))
    let beside = usageRound(besideService, [stubLogin("/one", provider: "one"), stubLogin("/two", provider: "two")], now: start)
    let onlyTwo = besideLogins.fetchCount("/one") == 0 && besideLogins.fetchCount("/two") == 1 && besideLogins.discardCount("two") == 0
    expect(beside["one"]?.gauges.isEmpty == true && beside["two"]?.gauges.count == 1 && onlyTwo, "Only the provider turned off is left out")

    // Turned off while a request is out: its answer is not shown.
    let outLogins = StubLogins()
    outLogins.delay = 0.3
    let outOff = UsageRequestsOff()
    let outService = LiveUsageService(plugins: [LoginStub(id: "stub", logins: outLogins)], storeDirectory: nil, requestsOff: outOff)
    let outRound = roundInBackground(outService, [a], now: start)
    outLogins.waitForRequest()
    outOff.current = ["stub"]
    outRound.wait()
    expect(outLogins.fetchCount("/a") == 1 && currentUsage(outService)["stub"]?.gauges.isEmpty != false, "An answer that comes in after the request was turned off is not shown, even before a round has taken the meters down")
    _ = usageRound(outService, [a], now: start.addingTimeInterval(1))
    expect(outLogins.discardCount("stub") == 1, "A copy that request made is deleted by the next round")

    // Turned off and on again while a request is out: that answer is not shown
    // either, and the login is asked afresh.
    let againLogins = StubLogins()
    againLogins.delay = 0.3
    let againOff = UsageRequestsOff()
    let againService = LiveUsageService(plugins: [LoginStub(id: "stub", logins: againLogins)], storeDirectory: nil, requestsOff: againOff)
    let againRound = roundInBackground(againService, [a], now: start)
    againLogins.waitForRequest()
    againOff.current = ["stub"]
    _ = usageRound(againService, [a], now: start)
    againOff.current = []
    _ = usageRound(againService, [a], now: start)
    againRound.wait()
    expect(againLogins.fetchCount("/a") == 1 && currentUsage(againService)["stub"] == nil, "An answer to a request sent before the request was turned off is not shown after it is turned on again")
    againLogins.delay = 0
    let afresh = usageRound(againService, [a], now: start.addingTimeInterval(1))["stub"]
    expect(againLogins.fetchCount("/a") == 2 && afresh?.gauges.count == 1, "The login is then asked afresh on the next round, not held to the refresh clock")

    // The same with no round in between to see the off: it still counts.
    let unseenLogins = StubLogins()
    unseenLogins.delay = 0.3
    let unseenOff = UsageRequestsOff()
    let unseenService = LiveUsageService(plugins: [LoginStub(id: "stub", logins: unseenLogins)], storeDirectory: nil, requestsOff: unseenOff)
    let unseenRound = roundInBackground(unseenService, [a], now: start)
    unseenLogins.waitForRequest()
    unseenOff.current = ["stub"]
    unseenOff.current = []
    unseenRound.wait()
    expect(unseenLogins.fetchCount("/a") == 1 && currentUsage(unseenService)["stub"]?.gauges.isEmpty != false, "Turned off and on again with no round in between, the answer sent before is still not shown")
    expect(UsageRequestsOff(["stub"]).timesTurnedOff.isEmpty && unseenOff.timesTurnedOff == ["stub": 1], "Each turning off is counted where it is set; starting off is not one")

    // Turned off while one login's credential is being read, as with a keychain
    // dialog open: the next login's is not read, and no request goes out.
    let midLogins = StubLogins()
    let midOff = UsageRequestsOff()
    midLogins.watch(midOff, onReadOf: "/a", turnOff: ["stub"])
    let midService = LiveUsageService(plugins: [LoginStub(id: "stub", logins: midLogins)], storeDirectory: nil, requestsOff: midOff)
    let mid = usageRound(midService, [a, b], now: start)["stub"]
    let stopped = midLogins.credentialReads("/a") == 1 && midLogins.credentialReads("/b") == 0 && midLogins.fetchCount("/a") == 0 && midLogins.fetchCount("/b") == 0
    expect(stopped && mid?.gauges.isEmpty != false, "Turned off during one login's credential read, the next login's is not read and no request is sent")
    expect(midLogins.copiesMade("/a") == 0, "That read makes no copy once it is off")
    midOff.current = []
    _ = usageRound(midService, [a], now: start.addingTimeInterval(1))
    expect(midLogins.credentialReads("/a") == 2, "The token that read came back with is not kept either: turned on again, it is read anew")

    // Turned off and on again during one login's credential read, as with a
    // keychain dialog open: the round it began in sends nothing, though it is on.
    let flickLogins = StubLogins()
    let flickOff = UsageRequestsOff()
    flickLogins.flipOnRead(of: "/a", flickOff, provider: "stub")
    let flickService = LiveUsageService(plugins: [LoginStub(id: "stub", logins: flickLogins)], storeDirectory: nil, requestsOff: flickOff)
    let flick = usageRound(flickService, [a, b], now: start)["stub"]
    let nothingSent = flickLogins.fetchCount("/a") == 0 && flickLogins.fetchCount("/b") == 0 && flickLogins.credentialReads("/b") == 0
    expect(nothingSent && flickLogins.copiesMade("/a") == 0 && flick?.gauges.isEmpty != false, "Turned off and on again during a credential read, that round reads no more, sends nothing and makes no copy")
    expect(flickOff.current.isEmpty && flickOff.timesTurnedOff == ["stub": 1], "(the request is on again by then, with one off counted)")

    // With the request on throughout, the copy is made.
    let keptLogins = StubLogins()
    let keptService = LiveUsageService(plugins: [LoginStub(id: "stub", logins: keptLogins)], storeDirectory: nil)
    _ = usageRound(keptService, [a], now: start)
    expect(keptLogins.copiesMade("/a") == 1 && UsageRequestGate.open.isWanted, "With the request on, a read makes its copy, and a read outside the usage service is never held back")

    // Setting the choice and deleting the copies is one step with respect to a
    // read: a gate taken before an off lets nothing through after it.
    let stepOff = UsageRequestsOff()
    let stepGate = stepOff.gate(for: "stub")
    var ranBefore = false, ranAfter = false, cleaned: Set<String> = []
    stepGate.ifWanted { ranBefore = true }
    stepOff.set(["stub"]) { cleaned = $0 }
    stepGate.ifWanted { ranAfter = true }
    stepOff.set([]) { _ in }
    stepGate.ifWanted { ranAfter = true }
    expect(ranBefore && !ranAfter && !stepGate.isWanted && cleaned == ["stub"], "A gate taken before the request was turned off lets nothing through after it, also once it is on again")
    expect(stepOff.gate(for: "stub").isWanted && !UsageRequestsOff(["stub"]).gate(for: "stub").isWanted, "A gate taken after it is on again is open, and one taken while off is shut")
    let shutOff = UsageRequestsOff(["stub"])
    let shutGate = shutOff.gate(for: "stub")
    shutOff.current = []
    expect(!shutGate.isWanted, "A gate taken while the request was off stays shut when it is turned on")

    // Turned off and on again between two rounds, so no round saw it off: what was
    // held is dropped all the same, and the logins are asked afresh.
    let gapLogins = StubLogins()
    gapLogins.setRevision("/a", "1")
    let gapOff = UsageRequestsOff()
    let gapService = LiveUsageService(plugins: [LoginStub(id: "stub", logins: gapLogins)], storeDirectory: nil, requestsOff: gapOff)
    _ = usageRound(gapService, [a], now: start)
    gapOff.current = ["stub"]
    gapOff.current = []
    let gap = usageRound(gapService, [a], now: start.addingTimeInterval(60))["stub"]
    let heldDropped = gapLogins.credentialReads("/a") == 2 && gapLogins.fetchCount("/a") == 2
    expect(heldDropped && gap?.gauges.count == 1, "Turned off and on again between two rounds, the token held and the refresh clock are dropped, and the login is asked afresh")
    _ = usageRound(gapService, [a], now: start.addingTimeInterval(120))
    expect(gapLogins.credentialReads("/a") == 2 && gapLogins.fetchCount("/a") == 2, "Only once: the round after that keeps to the clock again")

    // Turned off as one login's request goes out: no answer of that round is shown,
    // the other login's either, whichever of the two went out first.
    var shownAfterOff = 0
    for _ in 0..<40 {
        let lateLogins = StubLogins()
        let lateOff = UsageRequestsOff()
        lateLogins.watch(lateOff, onReadOf: "fetch /a", turnOff: ["stub"])
        let lateService = LiveUsageService(plugins: [LoginStub(id: "stub", logins: lateLogins)], storeDirectory: nil, requestsOff: lateOff)
        let late = usageRound(lateService, [a, b], now: start)["stub"]
        if late?.gauges.isEmpty == false { shownAfterOff += 1 }
    }
    expect(shownAfterOff == 0, "Turned off as a request goes out, none of that round's answers is shown")

    // Turned off between a round starting and that provider's turn in it: nothing
    // is read for it. Which provider goes first is not fixed, so both orders are
    // tried many times, and the rule holds in each: no credential of a provider is
    // read while its request is off.
    var readsWhileOff = 0, shownWhileOff = 0
    for _ in 0..<40 {
        let raceLogins = StubLogins()
        let raceOff = UsageRequestsOff()
        raceLogins.watch(raceOff, onReadOf: "one", turnOff: ["two"])
        let raceService = LiveUsageService(plugins: [LoginStub(id: "one", logins: raceLogins), LoginStub(id: "two", logins: raceLogins)], storeDirectory: nil, requestsOff: raceOff)
        let race = usageRound(raceService, [stubLogin("/one", provider: "one"), stubLogin("/two", provider: "two")], now: start)
        readsWhileOff += raceLogins.readsWhileOffCount()
        if race["two"]?.gauges.isEmpty == false { shownWhileOff += 1 }
    }
    expect(readsWhileOff == 0, "A round that reaches a provider after its request was turned off reads no credential for it")
    expect(shownWhileOff == 0, "And shows no answer for it, whichever of the two went first")

    // Meters stored by an earlier run are not read back while it is off, and
    // turning it off takes them out of the store.
    let store = FileManager.default.temporaryDirectory.appending(path: "agentnotch-usage-off-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: store) }
    let storedLogins = StubLogins()
    let storedPlugin = LoginStub(id: "stub", logins: storedLogins)
    let storedOff = UsageRequestsOff()
    let storedService = LiveUsageService(plugins: [storedPlugin], storeDirectory: store, requestsOff: storedOff)
    _ = usageRound(storedService, [a], now: start)
    let later = start.addingTimeInterval(60)
    expect(restoredUsage(storedPlugin, store: store, off: [], now: later)["stub"]?.gauges.count == 1, "Stored meters are read back at launch while the request is on")
    expect(restoredUsage(storedPlugin, store: store, off: ["stub"], now: later)["stub"] == nil, "And not while it is off")
    storedOff.current = ["stub"]
    _ = usageRound(storedService, [a], now: later)
    expect(restoredUsage(storedPlugin, store: store, off: [], now: later)["stub"] == nil, "Turning it off takes the stored meters out of the file")
}
