import Foundation

/// Pilot's own readings stand in while the sign-in's access token has run out:
/// only fresh and well-formed ones, never over a real sign-out, and without a
/// word on the sign-in or a request from the auto-anchor.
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
            ("older than 20 minutes", limits(at: -21 * 60)),
            ("from the future", limits(at: 3 * 60)),
            ("a negative percent", limits(session: "-1")),
            ("an impossible percent", limits(weekly: "6800")),
            ("a percent that is text", limits(session: "\"68\"")),
            ("a percent that is true", limits(session: "true")),
            ("no percent", limits(session: "null")),
            ("a 5-hour reset days away", limits(sessionReset: 2 * 86_400)),
            ("a weekly reset weeks away", limits(weeklyReset: 20 * 86_400)),
            ("a 5-hour reset long past", limits(sessionReset: -3600)),
            ("a weekly limit reset since", limits(at: -600, weeklyReset: -60)),
            ("a broken reset time", limits().replacingOccurrences(of: iso(3600), with: "soon")),
            ("no time of its own", "{\"limits\": []}"),
            ("no limits", "{\"at\": \(ms(-60)), \"limits\": []}"),
            ("not json", "not json"),
        ] {
            put(limits: body)
            check(read() == nil, "ignored: \(what)")
        }
        put(crew: crew(at: -21 * 60))
        check(read() == nil, "ignored: an old crew reading")
        put(crew: crew(session: "false"))
        check(read() == nil, "ignored: a malformed crew reading")
        put()
        check(read() == nil, "no Pilot, no reading")

        put(limits: limits(at: -600, session: "100", sessionReset: -60))
        check(used(read()) == [0, 14], "a 5-hour window that has reset since has nothing used")
        check(read()?.windows.first?.sessionIdle == true && read()?.windows.first?.blocked == false,
              "and shows as idle, not limited")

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
        var requests = 0
        var anchorAnswer: (AnchorOutcome, String) = (.sent, "ok")
        var nextRead: FetchResult = .failure("error: token_expired")
        model.signedOutAlert = { alerts += 1 }
        model.readingElsewhere = { LocalReading.fromPilot(folder: dir.path, now: $0) }
        model.readUsage = { nextRead }
        model.requestAnchor = { _ in requests += 1; return anchorAnswer }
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
            put(limits: limits(at: -21 * 60))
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

        // A real sign-out shows at once, over a fresh reading.
        for message in ["error: signin_required", "error: no_credentials",
                        "error: signed out — sign in to Claude Code again"] {
            model.apply(.failure(expired[0]), at: now)
            check(!model.needsSignIn, "the reading is on screen")
            model.apply(.failure(message), at: now)
            check(model.needsSignIn && model.error?.contains("sign-in needed") == true,
                  "never masks \(message)")
        }
        check(alerts == 1, "readings between sign-outs neither alert nor arm another alert")
        model.apply(live(), at: now)
        model.apply(.failure("error: signin_required"), at: now)
        check(alerts == 2, "a working read still arms the next alert")

        // --- Auto-anchor ---

        defer { model.autoAnchor = false }
        model.apply(.failure(expired[0]), at: now)
        model.autoAnchor = true
        settle()
        check(requests == 0, "no request while the reading shows an open window")
        check(abs((model.nextAnchor ?? .distantPast).timeIntervalSince(now) - 3660) < 2,
              "the next one waits for that window's reset")

        // An attempt that failed leaves no retry or warning once a window is open.
        anchorAnswer = (.failed, "can't read usage (token_expired)")
        put()
        model.apply(live(0), at: now.addingTimeInterval(-1))
        settle()
        check(requests == 1 && model.probeResult?.hasPrefix("retrying") == true, "a failed attempt says so")
        put(limits: limits())
        model.apply(.failure(expired[0]), at: now)
        check(model.probeResult == nil, "an open window takes the retry notice down")

        // Lapsed on a local reading: the backend would refuse, so nothing is asked.
        put(limits: limits(at: -600, sessionReset: -60))
        model.apply(.failure(expired[0]), at: now)
        model.maybeAutoAnchor(ignoringHold: true)
        settle()
        check(requests == 1 && model.nextAnchor == nil && model.probeResult == nil,
              "no attempt that can only fail")

        // The sign-in works again: the chain picks up at once.
        anchorAnswer = (.sent, "ok")
        nextRead = live()
        model.apply(live(0), at: now.addingTimeInterval(-1))
        settle()
        check(requests == 2, "the first working read opens the window")
    }
}
