import AppKit

/// The menu-bar sign-in state: shown only for a lapsed sign-in, never over stale
/// numbers, cleared by itself on a working read, and alerted once per lapse.
@main
struct SignInTests {
    static var failures = 0

    static func check(_ ok: Bool, _ what: String, line: Int = #line) {
        if !ok { failures += 1; print("FAIL line \(line): \(what)") }
    }

    static func reading(_ status: String = "ok") -> FetchResult {
        .success(CLIOutput(token_status: status, windows: [
            CLIWindow(name: "session", percent: 40, left: 60, resets_in_seconds: 3600, blocked: false),
            CLIWindow(name: "weekly", percent: 70, left: 30, resets_in_seconds: 86_400, blocked: false),
        ]))
    }

    static func main() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("claudius-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "claudius-tests-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }

        func makeModel() -> (UsageModel, () -> Int) {
            let model = UsageModel(live: false,
                                   history: UsageHistory(url: dir.appendingPathComponent("h.json")),
                                   store: store)
            var alerted = 0
            model.signedOutAlert = { alerted += 1 }
            return (model, { alerted })
        }

        let (model, alerts) = makeModel()
        model.apply(reading())
        let normalWidth = model.menuBarImage.size.width
        check(!model.needsSignIn, "a working read is not signed out")

        // Not sign-in problems: offline, service errors, rate limits, timeouts.
        for message in ["http_error_500", "claude-usage timed out", "backing off 300s",
                        "stale_token", "no usage data (exit 2)", "can't run claude-usage: x",
                        "error: token_expired",
                        "error: sign-in expired — Claude Code renews it the next time it is used",
                        "error: keychain_unreadable"] {
            model.apply(.failure(message))
            check(!model.needsSignIn, "\(message) must not show the sign-in state")
            check(model.menuBarImage.size.width == normalWidth, "\(message) keeps the normal item")
        }
        check(alerts() == 0, "no sign-in alert for other failures")

        // The sign-in lapses: every style turns into the one sign-in mark.
        model.apply(.failure("error: signin_required"))
        check(model.needsSignIn, "signin_required shows the sign-in state")
        for style in MenuBarStyle.allCases {
            model.menuBarStyle = style
            check(model.menuBarImage.size.width == 22, "\(style) shows the sign-in mark, not numbers")
            check(model.menuBarImage.accessibilityDescription == "Claude Code sign-in needed",
                  "\(style) sign-in mark is labelled")
        }
        model.menuBarStyle = .badges
        check(alerts() == 1, "the lapse alerts once")

        // Still signed out on later reads, and after a relaunch: no repeats.
        model.apply(.failure("error: signin_required"))
        model.apply(.failure("error: no_credentials"))
        model.apply(.failure("http_error_503"))
        model.apply(.failure("error: signin_required"))
        let (relaunched, relaunchedAlerts) = makeModel()
        relaunched.apply(.failure("error: signin_required"))
        check(alerts() == 1 && relaunchedAlerts() == 0, "no repeat alert in the same lapse")
        check(relaunched.needsSignIn, "relaunched model shows the sign-in state")

        // An old reading served from cache proves nothing: no new alert armed.
        model.apply(reading("stale"))
        check(!model.needsSignIn, "a served reading clears the mark")
        model.apply(.failure("error: signin_required"))
        check(alerts() == 1, "a stale reading does not arm a second alert")

        // A backend that prints only the sentence still counts as signed out.
        let (worded, _) = makeModel()
        worded.apply(.failure("error: signed out — sign in to Claude Code again"))
        check(worded.needsSignIn, "the signed-out sentence shows the sign-in state")

        // Signing in again: back to normal by itself, and the next lapse alerts.
        model.apply(reading("ok"))
        check(!model.needsSignIn, "a working read clears the sign-in state")
        check(model.menuBarImage.size.width == normalWidth, "back to the normal item")
        model.apply(.failure("error: signin_required"))
        check(alerts() == 2, "a later lapse alerts again")

        // Another watcher already alerts: the mark shows, the lapse stays counted,
        // nothing is posted here.
        model.apply(reading())
        model.alertedElsewhere = { true }
        model.apply(.failure("error: signin_required"))
        check(model.needsSignIn && alerts() == 2, "no second alert beside another watcher's")
        model.alertedElsewhere = { false }
        model.apply(.failure("error: signin_required"))
        check(alerts() == 2, "the lapse another watcher alerted stays alerted")
        model.apply(reading())

        // Pilot counts as alerting only while its board keeps its file fresh.
        let file = dir.appendingPathComponent("signin.json")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let now = Date()
        func pilot(_ body: String?) -> Bool {
            if let body { try? body.write(to: file, atomically: true, encoding: .utf8) }
            else { try? FileManager.default.removeItem(at: file) }
            return SignInWatchers.pilotRunning(path: file.path, now: now)
        }
        let ms = { (ago: TimeInterval) in Int((now.timeIntervalSince1970 - ago) * 1000) }
        check(pilot("{\"at\": \(ms(60)), \"out\": true}"), "fresh Pilot file: Pilot alerts")
        check(!pilot("{\"at\": \(ms(3600)), \"out\": true}"), "stale Pilot file: board stopped")
        check(!pilot("not json"), "broken Pilot file says nothing")
        check(!pilot(nil), "no Pilot: Claudius alerts")

        LocalReadingTests.run(in: dir.appendingPathComponent("local"))

        if failures > 0 { print("\(failures) failed"); exit(1) }
        print("app tests passed")
    }
}
