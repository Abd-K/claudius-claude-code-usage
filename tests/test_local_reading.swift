import Combine
import Foundation

/// Pilot's own readings stand in while the sign-in can't read usage, its access
/// token expired or its login gone: only recent and well-formed ones, and without
/// an alert. The auto-anchor keeps its chain going meanwhile, once per window.
enum LocalReadingTests {
    static func run(in dir: URL) {
        let fm = FileManager.default
        let now = Date()
        let suite = "claudius-tests-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        func check(_ ok: Bool, _ what: String, line: Int = #line) {
            SignInTests.check(ok, "local reading: " + what, line: line)
        }
        func ms(_ offset: TimeInterval) -> Int { Int((now.timeIntervalSince1970 + offset) * 1000) }
        func iso(_ offset: TimeInterval) -> String {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f.string(from: now.addingTimeInterval(offset))
        }
        func put(limits: String? = nil, crew: String? = nil) {
            for (name, body) in [("limits.json", limits), ("crew-limits.json", crew)] {
                let file = dir.appendingPathComponent(name)
                try? fm.removeItem(at: file)
                if let body { try? body.write(to: file, atomically: true, encoding: .utf8) }
            }
        }
        func limits(at: TimeInterval = -60, session: String = "68", sessionReset: TimeInterval = 3600,
                    weekly: String = "14", weeklyReset: TimeInterval = 86_400) -> String {
            """
            {"at": \(ms(at)), "limits": [
              {"kind": "five_hour", "percentUsed": \(session), "resetsAt": "\(iso(sessionReset))"},
              {"kind": "seven_day", "percentUsed": \(weekly), "resetsAt": "\(iso(weeklyReset))"}]}
            """
        }
        func crew(at: TimeInterval = -60, session: String = "71.5", weekly: String = "15",
                  sessionReset: TimeInterval = 3600, weeklyReset: TimeInterval = 86_400) -> String {
            """
            {"at": \(ms(at)), "session": {"used": \(session), "reset": \(ms(sessionReset))},
             "weekly": {"used": \(weekly), "reset": \(ms(weeklyReset))}, "extra": false}
            """
        }
        func read() -> LocalReading? { LocalReading.fromPilot(folder: dir.path, now: now) }
        func used(_ r: LocalReading?) -> [Double?] { r?.windows.map(\.percent) ?? [] }

        // --- Which reading counts ---

        put(limits: limits())
        check(used(read()) == [68, 14], "a fresh limits.json is read")
        check(read()?.windows.map(\.name) == ["session", "weekly"], "only the two main limits")
        check(read()?.windows.first?.left == 32, "what is left is worked out")
        check(abs((read()?.windows.first?.resetDate ?? .distantPast)
            .timeIntervalSince(now.addingTimeInterval(3600))) < 1, "the reset time is kept")
        put(crew: crew())
        check(used(read()) == [71.5, 15], "a fresh crew-limits.json is read")
        put(limits: limits(at: -300), crew: crew(at: -60))
        check(used(read()) == [71.5, 15], "the newest wins: crew")
        put(limits: limits(at: -60), crew: crew(at: -300))
        check(used(read()) == [68, 14], "the newest wins: limits")
        put(limits: limits(at: -300), crew: "{\"at\": \(ms(-60)), \"weekly\": {\"used\": 15, \"reset\": \(ms(86_400))}}")
        check(used(read()) == [68, 14], "a newer reading without the 5-hour meter is passed over")
        put(limits: limits(session: "100"))
        check(read()?.windows.first?.blocked == true, "a used-up limit is limited")

        for (what, body) in [
            ("older than 45 minutes", limits(at: -46 * 60)),
            ("from the future", limits(at: 3 * 60)),
            ("a negative percent", limits(session: "-1")),
            ("an impossible percent", limits(weekly: "6800")),
            ("a percent that is text", limits(session: "\"68\"")),
            ("a percent that is true", limits(session: "true")),
            ("no percent", limits(session: "null")),
            ("a 5-hour reset days away", limits(sessionReset: 2 * 86_400)),
            ("a weekly reset weeks away", limits(weeklyReset: 20 * 86_400)),
            ("a 5-hour reset long past", limits(sessionReset: -3600)),
            ("both limits reset since", limits(at: -600, sessionReset: -60, weeklyReset: -60)),
            ("a broken reset time", limits().replacingOccurrences(of: iso(3600), with: "soon")),
            ("no time of its own", "{\"limits\": []}"),
            ("no limits", "{\"at\": \(ms(-60)), \"limits\": []}"),
            ("not json", "not json"),
        ] {
            put(limits: body)
            check(read() == nil, "ignored: \(what)")
        }
        put(crew: crew(at: -46 * 60))
        check(read() == nil, "ignored: an old crew reading")
        put(crew: crew(session: "false"))
        check(read() == nil, "ignored: a malformed crew reading")
        put()
        check(read() == nil, "no Pilot, no reading")

        put(limits: limits(at: -44 * 60))
        check(used(read()) == [68, 14], "a reading from a gap between Pilot's is still used")
        put(limits: limits(at: -600, sessionReset: -60))
        check(read()?.windows.map(\.name) == ["weekly"], "a 5-hour window reset since is dropped")
        put(crew: crew(at: -600, weeklyReset: -60))
        check(read()?.windows.map(\.name) == ["session"], "a weekly window reset since is dropped")

        // --- What the app does with it ---

        func live(_ resetIn: Int = 3600, status: String = "ok") -> FetchResult {
            .success(CLIOutput(token_status: status, windows: [
                CLIWindow(name: "session", percent: 40, left: 60, resets_in_seconds: resetIn, blocked: false),
                CLIWindow(name: "weekly", percent: 12, left: 88, resets_in_seconds: 86_400, blocked: false),
                CLIWindow(name: "fable", percent: 30, left: 70, resets_in_seconds: 86_400, blocked: false),
            ]))
        }
        let history = UsageHistory(url: dir.appendingPathComponent("history.json"))
        let model = UsageModel(live: false, history: history, store: store)
        var alerts = 0
        model.signedOutAlert = { alerts += 1 }
        model.readingElsewhere = { LocalReading.fromPilot(folder: dir.path, now: $0) }
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.15)) }

        let expired = ["error: token_expired",
                       "error: sign-in expired — Claude Code renews it the next time it is used"]
        let wording = "Sign-in expired — Claude Code renews it when next used"

        model.apply(live(), at: now.addingTimeInterval(-3000))
        let width = model.menuBarImage.size.width
        for message in expired {
            put()
            model.apply(.failure(message), at: now)
            check(model.error == wording && !model.needsSignIn, "without Pilot, today's wording")
            put(limits: limits(at: -46 * 60))
            model.apply(.failure(message), at: now)
            check(model.error == wording, "a stale reading leaves today's wording")
            put(limits: limits())
            model.apply(.failure(message), at: now)
            check(model.error == nil && !model.needsSignIn, "a fresh reading shows no warning")
            check(model.windows.map(\.percent) == [68, 14], "its numbers are shown, with no Fable")
            check(abs(model.updatedAt!.timeIntervalSince(now) + 60) < 1, "dated by the reading itself")
            check(model.menuBarImage.accessibilityDescription == nil, "no sign-in mark")
        }
        check(model.menuBarImage.size.width >= 47 && width >= 47, "the normal menu-bar item")
        model.apply(.failure(expired[0]), at: now)
        check(history.points.count == 2, "one reading is recorded once")
        put(limits: limits(at: -120, session: "60"))
        model.apply(.failure(expired[0]), at: now)
        check(history.points.count == 2, "the record never runs backwards")

        put()
        model.apply(.failure(expired[0]), at: now)
        check(model.error == wording && model.windows.map(\.percent) == [60, 14],
              "Pilot stopped: the last numbers stay, with today's wording")

        put(limits: limits())
        for message in ["http_error_500", "error: keychain_unreadable", "backing off 300s"] {
            model.apply(.failure(message), at: now)
            check(model.error != nil, "not used for \(message)")
        }

        // Signed out with readings still coming in: shown as normal, with only the
        // sign-in button's state set, and no alert.
        let signOuts = ["error: signin_required", "error: no_credentials",
                        "error: signed out — sign in to Claude Code again"]
        for message in signOuts {
            put(limits: limits(at: -40 * 60))
            model.apply(live(), at: now)
            model.apply(.failure(message), at: now)
            check(model.needsSignIn && model.error == nil, "\(message) offers the sign-in, no warning")
            check(model.windows.map(\.percent) == [68, 14], "\(message) shows the reading")
            check(abs(model.updatedAt!.timeIntervalSince(now) + 2400) < 1, "with its real time")
            check(model.menuBarImage.accessibilityDescription == nil
                  && model.menuBarImage.size.width >= 47, "\(message) keeps the normal item")
        }
        check(alerts == 0, "no sign-out alert while readings come in")

        // They stop: the sign-out shows as ever, alerted once for the whole lapse.
        for message in signOuts {
            put(limits: limits(at: -46 * 60))
            model.apply(.failure(message), at: now)
            check(model.needsSignIn && model.error?.contains("sign-in needed") == true,
                  "without a usable reading \(message) shows")
            check(model.menuBarImage.accessibilityDescription == "Claude Code sign-in needed",
                  "\(message) shows the sign-in mark")
            put(limits: limits())
            model.apply(.failure(message), at: now)
            check(model.menuBarImage.accessibilityDescription == nil, "a new reading takes the mark down")
        }
        check(alerts == 1, "readings coming and going alert once in all")
        put()
        model.apply(live(), at: now)
        check(!model.needsSignIn, "a working read ends the lapse")
        model.apply(.failure("error: signin_required"), at: now)
        check(alerts == 2, "and arms the next alert")

        // A limit the readings leave out is weighed against when it was last seen.
        var compared: [String: [Double?]] = [:]
        model.apply(live(), at: now)
        put(limits: limits())
        model.apply(.failure(expired[0]), at: now)
        model.limitAlerts = { old, new in
            for w in new { compared[w.name] = [old.first { $0.name == w.name }?.percent, w.percent] }
        }
        model.apply(live(), at: now)
        check(compared["fable"] == [30, 30] && compared["session"] == [68, 40],
              "limit alerts carry across a local reading")
        model.limitAlerts = nil

        check(model.requestAnchor(true) == (.failed, "not live"), "a model that isn't live sends nothing")
        if case .failure("not live") = model.readUsage() {} else { check(false, "nor reads the real usage") }

        // --- Auto-anchor ---

        // The backend refuses a plain request while it can't read usage, as the real
        // one does; a forced one gets `answer`.
        func opener(_ store: UserDefaults, pilot: Bool = true) -> (UsageModel, () -> [Bool], (FetchResult, (AnchorOutcome, String)) -> Void) {
            let m = UsageModel(live: false, history: history, store: store)
            var calls: [Bool] = []
            var read: FetchResult = .failure(expired[0])
            var answer: (AnchorOutcome, String) = (.sent, "ok")
            m.readingElsewhere = { LocalReading.fromPilot(folder: dir.path, now: $0) }
            m.besidePilot = { pilot }
            m.readUsage = { read }
            m.requestAnchor = { force in
                calls.append(force)
                if !force, case .failure(let why) = read {
                    return (.failed, "can't read usage (\(why.replacingOccurrences(of: "error: ", with: "")))")
                }
                return answer
            }
            return (m, { calls }, { read = $0; answer = $1 })
        }
        func freshStore() -> UserDefaults {
            store.removePersistentDomain(forName: suite)
            return store
        }
        defer { UserDefaults.standard.removeObject(forKey: "autoAnchor") }
        UserDefaults.standard.set(true, forKey: "autoAnchor")
        let out = FetchResult.failure(expired[0])

        // A window known to be open is left alone, whatever the reading's age.
        for age: TimeInterval in [-60, -21 * 60] {
            let (m, calls, _) = opener(freshStore())
            put(limits: limits(at: age))
            m.apply(out, at: now)
            m.maybeAutoAnchor(ignoringHold: true)
            settle()
            check(calls().isEmpty, "no request while the reading shows an open window")
            check(abs((m.nextAnchor ?? .distantPast).timeIntervalSince(now) - 3660) < 2,
                  "the next one waits for that window's reset")
        }

        // It ended: one request goes out, and only one, across polls and a relaunch.
        do {
            let kept = freshStore()
            let (m, calls, _) = opener(kept)
            put(limits: limits(at: -600, sessionReset: -60))
            m.apply(out, at: now)
            settle()
            check(calls() == [false, true], "an ended window gets its request despite the expired token")
            check(m.probeResult?.hasPrefix("✓") == true && m.error == nil, "and no warning")
            for _ in 0..<3 { m.apply(out, at: now); m.maybeAutoAnchor(ignoringHold: true); settle() }
            check(calls().count == 2, "later polls don't repeat it")
            let (again, more, _) = opener(kept)
            again.apply(out, at: now)
            settle()
            check(more().isEmpty, "nor does a relaunch")
            kept.set(now.addingTimeInterval(-31 * 60), forKey: "anchorSentAt")
            again.apply(out, at: now)
            settle()
            check(more() == [false, true], "half an hour on, a fresh reading with no window allows another")
        }

        // Without Pilot the last window seen decides, then five hours from a request.
        do {
            let kept = freshStore()
            put()
            let (m, calls, _) = opener(kept)
            m.apply(live(3600), at: now)
            m.apply(out, at: now)
            settle()
            check(calls().isEmpty && m.error == wording, "no Pilot: the last window seen is still open")
            let (ended, endedCalls, _) = opener(kept)
            ended.apply(live(1), at: Date().addingTimeInterval(-0.9))
            kept.set(now.addingTimeInterval(-4 * 3600), forKey: "anchorSentAt")
            settle()
            ended.apply(out, at: Date())
            settle()
            check(endedCalls() == [false, true], "no Pilot: that window ended, so a request goes out")
            for (hours, sends) in [(4.0, false), (5.1, true)] {
                let (blind, blindCalls, _) = opener(kept)
                kept.set(now.addingTimeInterval(-hours * 3600), forKey: "anchorSentAt")
                blind.apply(out, at: now)
                settle()
                check(blindCalls().contains(true) == sends, "nothing known, \(hours) h after a request")
            }
        }

        // Only where Pilot isn't may the backend have Claude Code renew the sign-in.
        check(UsageModel.usageArguments(besidePilot: true) == ["--json"], "beside Pilot nothing renews")
        check(UsageModel.usageArguments(besidePilot: false) == ["--json", "--auto-refresh"], "elsewhere it may")

        // A read under way may be sending that very message: no second one.
        do {
            let (m, calls, _) = opener(freshStore())
            put(limits: limits(at: -600, sessionReset: -60))
            m.isFetching = true
            m.apply(out, at: now)
            settle()
            check(calls() == [false] && m.probeResult == nil, "nothing is forced during a read")
            m.isFetching = false
            m.apply(out, at: now)
            settle()
            check(calls() == [false, false, true], "the read's own result brings it")
        }

        // Nobody was signed out on a Mac where usage was never read.
        do {
            put()
            let unread = UsageHistory(url: dir.appendingPathComponent("unread.json"))
            let m = UsageModel(live: false, history: unread, store: freshStore())
            var told = 0
            m.signedOutAlert = { told += 1 }
            m.apply(.failure(signOuts[1]), at: now)
            check(told == 0 && m.menuBarImage.accessibilityDescription == nil, "no alarm before the first reading")
            check(m.needsSignIn && m.error != nil, "the panel still offers the sign-in")
            m.apply(live(), at: now)
            m.apply(.failure(signOuts[1]), at: now)
            check(told == 1 && m.menuBarImage.accessibilityDescription != nil, "after one, a sign-out shows")
        }

        // A copy left by an old source install gives way to a newer one.
        do {
            func backend(_ name: String, _ body: String) -> String {
                let path = dir.appendingPathComponent(name).path
                fm.createFile(atPath: path, contents: Data(body.utf8), attributes: [.posixPermissions: 0o755])
                return path
            }
            let old = backend("old", "def refresh_via_cli(state):"), new = backend("new", "def get_usage():")
            let other = backend("other", "#"), none = dir.appendingPathComponent("none").path
            check(Backend.pick([old, new]) == new, "a newer backend is used over an old one")
            check(Backend.pick([new, other]) == new && Backend.pick([other, new]) == other, "else the first installed")
            check(Backend.pick([none, old]) == old && Backend.pick([none]) == none, "an old one beats none")
        }

        // A newer reading with an open window stops a request already on its way.
        do {
            let (m, calls, _) = opener(freshStore())
            put()
            m.apply(live(0), at: now.addingTimeInterval(-1))
            put(limits: limits())
            settle()
            check(calls() == [false] && m.probeResult == nil, "the last word is the newest reading's")
        }

        // Signed out, a reading with no open window gets one forced request, and only
        // one, across polls and a relaunch. The sign-in stays offered, without alarm.
        for message in signOuts.prefix(2) {
            let gone = FetchResult.failure(message)
            let kept = freshStore()
            let (m, calls, set) = opener(kept)
            var told = 0
            m.signedOutAlert = { told += 1 }
            set(gone, (.sent, "ok"))
            put(limits: limits(at: -600, sessionReset: -60))
            m.apply(gone, at: now)
            settle()
            check(calls() == [false, true], "\(message): an ended window gets its request")
            check(m.probeResult?.hasPrefix("✓") == true && m.error == nil && m.needsSignIn && told == 0,
                  "\(message): said as ever, the sign-in still offered")
            for _ in 0..<3 { m.apply(gone, at: now); m.maybeAutoAnchor(ignoringHold: true); settle() }
            check(calls().count == 2, "\(message): later polls don't repeat it")
            let (again, more, setAgain) = opener(kept)
            setAgain(gone, (.sent, "ok"))
            again.apply(gone, at: now)
            again.maybeAutoAnchor(ignoringHold: true)
            settle()
            check(more().isEmpty, "\(message): nor does a relaunch")
            put(limits: limits(at: -21 * 60, sessionReset: -60))
            kept.set(now.addingTimeInterval(-31 * 60), forKey: "anchorSentAt")
            again.apply(gone, at: now)
            settle()
            check(more().isEmpty, "\(message): nor an old reading half an hour on")
            put(limits: limits(at: -600, sessionReset: -60))
            again.apply(gone, at: now)
            settle()
            check(more() == [false, true], "\(message): a fresh one with no window allows another")
        }
        let gone = FetchResult.failure(signOuts[0])

        // Signed out with a window open: nothing, until a minute past its reset.
        for age: TimeInterval in [-60, -21 * 60] {
            let (m, calls, set) = opener(freshStore())
            set(gone, (.sent, "ok"))
            put(limits: limits(at: age))
            m.apply(gone, at: now)
            m.maybeAutoAnchor(ignoringHold: true)
            settle()
            check(calls().isEmpty, "signed out: no request while a window is open")
            check(abs((m.nextAnchor ?? .distantPast).timeIntervalSince(now) - 3660) < 2,
                  "signed out: the next one waits for its reset")
        }

        // Signed out without Pilot: never forced, and it shows as ever.
        do {
            let (m, calls, set) = opener(freshStore(), pilot: false)
            var told = 0
            m.signedOutAlert = { told += 1 }
            set(gone, (.sent, "ok"))
            put()
            m.apply(gone, at: now)
            settle()
            check(calls().isEmpty && m.probeResult == nil, "no Pilot: signed out asks for nothing")
            m.maybeAutoAnchor()
            settle()
            check(calls() == [false], "no Pilot: a timer's request is not forced")
            check(m.needsSignIn && m.error?.contains("sign-in needed") == true && told == 1
                  && m.menuBarImage.accessibilityDescription == "Claude Code sign-in needed",
                  "no Pilot: the mark, the button and one alert")
        }

        // Beside Pilot with everything idle, so no fresh reading: one request per
        // window all the same, and the sign-out shows and alerts as ever.
        for old in [nil, limits(at: -46 * 60, sessionReset: -60)] {
            let kept = freshStore()
            let (m, calls, set) = opener(kept)
            var told = 0
            m.signedOutAlert = { told += 1 }
            func marked() -> Bool {
                m.needsSignIn && m.error?.contains("sign-in needed") == true && told == 1
                    && m.menuBarImage.accessibilityDescription == "Claude Code sign-in needed"
            }
            set(gone, (.sent, "ok"))
            put(limits: old)
            m.apply(gone, at: now)
            check(marked(), "idle: the mark, the button and one alert")
            settle()
            check(calls() == [false, true], "idle: nothing known open, so a request goes out")
            for _ in 0..<3 { m.apply(gone, at: now); m.maybeAutoAnchor(ignoringHold: true); settle() }
            check(calls().count == 2 && marked(), "idle: later polls don't repeat it, nor the alert")
            for (hours, sends) in [(0.0, false), (0.6, false), (4.9, false), (5.1, true)] {
                let (again, more, setAgain) = opener(kept)
                setAgain(gone, (.sent, "ok"))
                kept.set(now.addingTimeInterval(-hours * 3600), forKey: "anchorSentAt")
                again.apply(gone, at: now)
                settle()
                check(more() == (sends ? [false, true] : []), "idle: relaunched \(hours) h after a request")
            }
        }

        // Idle, the last window seen decides first: it is waited out, then followed.
        do {
            let kept = freshStore()
            let (m, calls, set) = opener(kept)
            set(gone, (.sent, "ok"))
            put(limits: limits())
            m.apply(gone, at: now)
            put()
            m.apply(gone, at: now)
            m.maybeAutoAnchor(ignoringHold: true)
            settle()
            check(calls().isEmpty, "idle: no request while the last window seen is open")
            check(abs((m.nextAnchor ?? .distantPast).timeIntervalSince(now) - 3660) < 2,
                  "idle: the next one waits for its reset")

            let (ended, endedCalls, setEnded) = opener(kept)
            setEnded(live(1), (.sent, "ok"))
            ended.apply(live(1), at: Date().addingTimeInterval(-0.9))
            kept.set(now.addingTimeInterval(-4 * 3600), forKey: "anchorSentAt")
            settle()
            setEnded(gone, (.sent, "ok"))
            ended.apply(gone, at: Date())
            settle()
            check(endedCalls() == [false, true], "idle: that window ended, so a request goes out")
            ended.apply(gone, at: Date())
            ended.maybeAutoAnchor(ignoringHold: true)
            settle()
            check(endedCalls().count == 2, "idle: once")
        }

        // A backend that can't send while signed out: the usual backoff, in silence,
        // whether or not a reading stands in.
        for idle in [false, true] {
            let kept = freshStore()
            let (m, calls, set) = opener(kept)
            var told = 0, said: [String] = []
            m.signedOutAlert = { told += 1 }
            let watch = m.$probeResult.sink { if let text = $0 { said.append(text) } }
            defer { watch.cancel() }
            set(gone, (.failed, "probe exit 1"))
            put(limits: idle ? nil : limits(at: -600, sessionReset: -60))
            m.apply(gone, at: now)
            settle()
            for _ in 0..<3 { m.apply(gone, at: now); m.maybeAutoAnchor(); settle() }
            check(calls() == [false, true], "refused: polls wait for the retry")
            check(kept.object(forKey: "anchorSentAt") == nil, "refused: not counted as sent")
            for _ in 0..<6 {   // the retries, without their minutes
                m.maybeAutoAnchor(ignoringHold: true)
                settle()
            }
            check(calls().count == 14, "refused: each retry is one request")
            for _ in 0..<3 { m.apply(gone, at: now); m.maybeAutoAnchor(); settle() }
            check(calls().count == 14, "refused: then it holds")
            check(said.isEmpty && (m.error == nil) == !idle && told == (idle ? 1 : 0),
                  "refused: no text, not even briefly, and no alert of its own")
            put()
            m.apply(gone, at: now)
            settle()
            check(calls().count == 14 && said.isEmpty && told == 1,
                  "refused, then no reading: only the sign-out shows")
        }

        // Trouble from before the login went is not left in the panel.
        for idle in [false, true] {
            let (m, calls, set) = opener(freshStore())
            set(out, (.failed, "offline"))
            put(limits: limits(at: -600, sessionReset: -60))
            m.apply(out, at: now)
            settle()
            check(m.probeResult?.hasPrefix("retrying") == true, "trouble while signed in shows")
            if idle { put() }
            set(gone, (.sent, "ok"))
            m.apply(gone, at: now)
            settle()
            check(m.probeResult == nil && calls().count == 2, "the sign-out takes it down and keeps the wait")
        }

        // A request that timed out may have gone through, so it counts as sent.
        for idle in [false, true] {
            let kept = freshStore()
            let (m, calls, set) = opener(kept)
            set(gone, (.failed, "probe timed out"))
            put(limits: idle ? nil : limits(at: -600, sessionReset: -60))
            m.apply(gone, at: now)
            settle()
            m.maybeAutoAnchor(ignoringHold: true)
            settle()
            let (again, more, setAgain) = opener(kept)
            setAgain(gone, (.sent, "ok"))
            again.apply(gone, at: now)
            settle()
            check(calls() == [false, true] && more().isEmpty && m.probeResult == nil,
                  "a timed-out request is not repeated")
        }

        // A relaunch while the request is still on its way sends no second one.
        for idle in [false, true] {
            let kept = freshStore()
            let (m, _, _) = opener(kept)
            let (again, more, setAgain) = opener(kept)
            setAgain(gone, (.sent, "ok"))
            var forced = 0
            m.readUsage = { gone }
            m.requestAnchor = { force in
                guard force else { return (.failed, "can't read usage (no_credentials)") }
                forced += 1
                DispatchQueue.main.sync { again.apply(gone, at: now) }
                Thread.sleep(forTimeInterval: 0.05)
                return (.sent, "ok")
            }
            put(limits: idle ? nil : limits(at: -600, sessionReset: -60))
            m.apply(gone, at: now)
            settle()
            settle()
            check(forced == 1 && more().isEmpty, "a relaunch mid-request sends nothing")
        }

        // The login ends as the window does: one request, whichever comes first.
        do {
            let (m, calls, set) = opener(freshStore())
            put(limits: limits(at: -600, sessionReset: -60))
            set(gone, (.sent, "ok"))
            m.apply(live(0), at: now.addingTimeInterval(-1))   // the last read that worked
            settle()
            check(calls() == [false, true] && m.needsSignIn && m.error == nil, "login gone at the reset: sent once")
            m.apply(gone, at: now)
            m.maybeAutoAnchor(ignoringHold: true)
            settle()
            check(calls().count == 2, "and not again")

            let (sent, sentCalls, setSent) = opener(freshStore())
            setSent(live(0), (.sent, "ok"))
            sent.apply(live(0), at: now.addingTimeInterval(-1))
            settle()
            setSent(gone, (.sent, "ok"))
            sent.apply(gone, at: now)
            sent.maybeAutoAnchor(ignoringHold: true)
            settle()
            check(sentCalls() == [false], "login gone just after a request: no second one")
        }

        // The same with no fresh reading; without Pilot only the usual sign-out.
        for pilot in [true, false] {
            let (m, calls, set) = opener(freshStore(), pilot: pilot)
            put()
            set(gone, (.sent, "ok"))
            m.apply(live(0), at: now.addingTimeInterval(-1))
            settle()
            check(calls() == (pilot ? [false, true] : [false]) && m.needsSignIn && m.error != nil,
                  "login gone at the reset: sent once beside Pilot, nothing forced elsewhere")
        }

        // Readings that stop while a retry is due don't end the chain, nor add text.
        do {
            let (m, calls, set) = opener(freshStore())
            put(limits: limits(at: -600, sessionReset: -60))
            set(gone, (.failed, "probe exit 1"))
            m.apply(gone, at: now)
            settle()
            put()
            set(gone, (.sent, "ok"))
            m.apply(gone, at: now)
            settle()
            check(calls().count == 2 && m.probeResult == nil, "the retry keeps its wait")
            m.maybeAutoAnchor(ignoringHold: true)
            settle()
            check(calls() == [false, true, false, true], "and then goes out")
        }

        // A backend that calls it running, unseen here, is not asked again at once.
        do {
            let (m, calls, set) = opener(freshStore())
            put(limits: limits(at: -600, sessionReset: -60))
            set(gone, (.skipped, "5h limit already running"))
            m.apply(gone, at: now)
            settle()
            check(calls() == [false, true] && m.probeResult == nil, "a skipped request waits too")
        }

        // A request that fails says so, backs off, and is taken down by a window.
        do {
            let (m, calls, set) = opener(freshStore())
            set(out, (.failed, "offline"))
            put(limits: limits(at: -600, sessionReset: -60))
            m.apply(out, at: now)
            settle()
            check(m.probeResult?.hasPrefix("retrying") == true, "a failed request says so")
            m.apply(out, at: now)
            settle()
            check(calls() == [false, true], "and waits before the next try")
            put(limits: limits())
            m.apply(out, at: now)
            check(m.probeResult == nil, "an open window takes the notice down")
        }

        // With a working sign-in the backend still decides, unforced.
        do {
            let (m, calls, set) = opener(freshStore())
            set(live(), (.sent, "ok"))
            put()
            m.apply(live(0), at: now.addingTimeInterval(-1))
            settle()
            check(calls() == [false], "a working read leaves the check to the backend")
        }
    }
}
