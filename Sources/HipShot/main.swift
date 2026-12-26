import AppKit
import SwiftUI
import HipShotBundleShim
import KeyboardShortcuts
import SwiftMath
import ServiceManagement

// First, before any dependency can touch its resources: inside the .app, the SPM
// dependencies' Bundle.module would otherwise trap (see HipShotBundleShim.m).
HipShotInstallResourceBundleRedirect()

// For uninstall.sh: "Launch at login" lives in macOS (Background Task Management),
// not in HipShot's files, and only the app itself can withdraw it cleanly.
if CommandLine.arguments.contains("--unregister-login-item") {
    let service = SMAppService.mainApp
    if service.status == .enabled || service.status == .requiresApproval {
        do {
            try service.unregister()
            print("login item: unregistered")
        } catch {
            print("login item: could not unregister (\(error.localizedDescription))")
            exit(1)
        }
    } else {
        print("login item: not registered")
    }
    exit(0)
}

// Agents monitor, headless: one full read of the coding-agent logs (or the
// folders in HIPSHOT_AGENT_ROOTS), then totals, limits and live turns.
if CommandLine.arguments.contains("--smoke-agents") {
    let started = Date()
    let snapshot = AgentMonitor.smokeSnapshot()
    print(String(format: "agents: read in %.2fs; present: %@", Date().timeIntervalSince(started),
                 snapshot.kindsPresent.sorted().map(\.rawValue).joined(separator: ", ")))
    for period in AgentPeriod.allCases {
        guard let summary = snapshot.periods[period] else { continue }
        print("\(period.label): \(AgentFormat.cost(summary.total.cost, partial: summary.total.unpriced)) · "
              + "\(AgentFormat.tokens(summary.total.tokens.total)) tokens · \(summary.total.responses) responses")
        for kind in AgentKind.allCases {
            guard let t = summary.byKind[kind] else { continue }
            print("  \(kind.displayName): \(AgentFormat.cost(t.cost, partial: t.unpriced)) · "
                  + "in \(t.tokens.input) cw \(t.tokens.cacheWrite) cr \(t.tokens.cacheRead) out \(t.tokens.written)")
        }
        for row in summary.models { print("  model \(row.name): \(AgentFormat.cost(row.totals.cost, partial: row.totals.unpriced))") }
    }
    for (kind, limits) in snapshot.limits.sorted(by: { $0.key < $1.key }) {
        let windows = limits.windows.map { w in
            "\(w.label) \(Int(w.usedPercent))%" + (w.resetsAt.map { " (resets in \(AgentFormat.countdown(to: $0)))" } ?? "")
        }
        print("limits \(kind.rawValue)\(limits.plan.map { " [\($0)]" } ?? ""): \(windows.joined(separator: ", "))")
    }
    for turn in snapshot.live {
        print("live \(turn.kind.rawValue) \(turn.project) \(turn.model) for \(AgentFormat.elapsed(Date().timeIntervalSince(turn.started))) "
              + "· \(AgentFormat.tokens(turn.tokens.written)) written · \(turn.cost.map { AgentFormat.cost($0) } ?? "?")")
    }
    exit(0)
}

// Headless streaming checks (no UI):
//   HIPSHOT_API_KEY=… .build/debug/HipShot --smoke          plain streaming
//   HIPSHOT_API_KEY=… .build/debug/HipShot --smoke-search   agentic loop w/ DuckDuckGo
let smokePlain = CommandLine.arguments.contains("--smoke")
let smokeSearch = CommandLine.arguments.contains("--smoke-search")
// Verifies the default system prompt actually elicits <pasteable> blocks.
let smokePasteable = CommandLine.arguments.contains("--smoke-pasteable")
if smokePlain || smokeSearch || smokePasteable {
    Task {
        let env = ProcessInfo.processInfo.environment
        let config = ProviderConfig(
            baseURL: env["HIPSHOT_BASE_URL"] ?? ProviderConfig.defaultBaseURL,
            apiKey: env["HIPSHOT_API_KEY"] ?? "",
            model: env["HIPSHOT_MODEL"] ?? ProviderConfig.defaultModel
        )
        let prompt = smokeSearch
            ? "What is the latest stable release version of the Zed editor? Use web_search to check — do not answer from memory. Reply with just the version number and the source URL."
            : smokePasteable
                ? "Give me a reusable conventional-commit message template for bug fixes, ready to copy."
                : "Reply with exactly: HipShot streaming OK"
        print("smoke: \(config.baseURL) model=\(config.model) search=\(smokeSearch) pasteable=\(smokePasteable)")
        var chunks = 0
        var reasoningChars = 0
        var history = [OpenAIChatClient.WireMessage(role: "user", content: .text(prompt))]
        if smokePasteable {
            history.insert(
                OpenAIChatClient.WireMessage(role: "system", content: .text(ChatStore.defaultSystemPrompt)),
                at: 0
            )
        }
        for await event in OpenAIChatClient.run(
            history: history,
            config: config,
            webAccess: smokeSearch ? .localTools(.duckduckgo) : nil
        ) {
            switch event {
            case .partial:
                chunks += 1
            case .activity(let text):
                print("[activity] \(text)")
            case .status(let text):
                print("[status] \(text)")
            case .reasoning(let text):
                reasoningChars = text.count
            case .done(let text):
                print("chunks=\(chunks) reasoningChars=\(reasoningChars)\nfinal=\(text)")
                if smokePasteable {
                    let blocks = MarkdownRenderer.segments(text).compactMap { segment -> String? in
                        if case .pasteable(let title, let content) = segment {
                            return "title=\(title ?? "-") chars=\(content.count)"
                        }
                        return nil
                    }
                    print("pasteableBlocks=\(blocks.count) \(blocks.joined(separator: " | "))")
                    exit(blocks.isEmpty ? 1 : 0)
                }
                exit(text.isEmpty ? 1 : 0)
            case .error(let message):
                print("ERROR: \(message)")
                exit(1)
            case .contentRejected(let capability, let message):
                print("ERROR (\(capability.rawValue) rejected): \(message)")
                exit(1)
            }
        }
        exit(1)
    }
    RunLoop.main.run()
}

// Typewriter pacing (no network, no UI): replays the drain's step law against a
// synthetic fast provider. Guards the invariant that regressed once — while the
// answer is still arriving the reveal must run at a fixed rate and FALL BEHIND;
// a backlog-proportional step settles at reveal-rate == arrival-rate, which made
// "Per-character" render identically to "By chunk".
if CommandLine.arguments.contains("--smoke-typewriter") {
    // (total chars, provider chars/sec, max seconds the reveal may trail arrival)
    let cases: [(total: Int, arrival: Double, slack: Double)] = [
        (600, 900, 8), (3_000, 900, 10), (20_000, 1_500, 12),
    ]
    var failures: [String] = []
    for probe in cases {
        let arrivalMs = Int(Double(probe.total) / probe.arrival * 1000)
        var revealed = 0, elapsed = 0, revealedAtArrival = -1
        while revealed < probe.total, elapsed < 300_000 {
            if revealedAtArrival < 0, elapsed >= arrivalMs { revealedAtArrival = revealed }
            let arrived = min(probe.total, Int(probe.arrival * Double(elapsed) / 1000))
            let backlog = arrived - revealed
            if backlog > 0 {
                revealed += ChatStore.typewriterStep(
                    backlog: backlog,
                    interval: ChatStore.typewriterInterval(forLength: arrived),
                    finished: elapsed >= arrivalMs
                )
            }
            elapsed += ChatStore.typewriterInterval(forLength: arrived)
        }
        if revealedAtArrival < 0 { revealedAtArrival = revealed }
        let trail = Double(elapsed - arrivalMs) / 1000
        // THE assertion: how fast text appeared while the model was still producing.
        // Not the tail — the old backlog/12 catch-up also kept typing ~1s past the
        // end, yet during the answer it ran at the provider's rate, which is exactly
        // what made it look like .byChunk. Anything near the arrival rate is a mirror,
        // not a typewriter. (A short answer can pass this trivially: it ends before
        // the lag has room to build. The 3k/20k probes are the ones that discriminate.)
        let displayRate = Double(revealedAtArrival) / (Double(arrivalMs) / 1000)
        let paced = displayRate <= probe.arrival * 0.75
        let bounded = revealed == probe.total && trail <= probe.slack
        print(String(format: "%6d chars @%.0f/s → arrival %.1fs, reveal %.1fs (trail %.1fs), shown while streaming %.0f chars/s %@",
                     probe.total, probe.arrival, Double(arrivalMs) / 1000, Double(elapsed) / 1000,
                     trail, displayRate, paced && bounded ? "ok" : "BAD"))
        if !paced {
            failures.append(String(format: "%d: reveal mirrors arrival (%.0f of %.0f chars/s)",
                                   probe.total, displayRate, probe.arrival))
        }
        if !bounded { failures.append("\(probe.total): reveal trails \(trail)s / revealed \(revealed)") }
    }
    // Delta 4 / 6b: the per-sentence commit law. Replays the same synthetic
    // provider through ChatStore.sentenceCommitLength and checks the three things
    // the mode promises — commits land on sentence boundaries, never inside an
    // open code fence, and are paced (≥140 ms apart while arriving, ≥60 ms after)
    // without blowing the 6 s drain ceiling on a long answer.
    let unit = """
    Margins held through Q2, but two suppliers now carry most of the risk. Acme and \
    Delta both feed final assembly, so a stall at either blocks shipments.

    Here is the check:

    ```swift
    let ratio = 1.5 // note. a period mid-fence, and no boundary may land here
    print(ratio)
    ```

    I'd dual-source the top parts before Q3. That is the whole recommendation!

    """

    /// Independent of the implementation: is `index` a legal commit point?
    func isBoundary(_ chars: [Character], _ index: Int) -> Bool {
        if index == chars.count { return true }
        guard index > 0 else { return false }
        let prev = chars[index - 1]
        if prev == "\n" { return true }
        if prev == "." || prev == "!" || prev == "?" { return chars[index].isWhitespace }
        return false
    }

    /// Number of ``` fence lines before `index` — odd means the fence is open.
    func fencesBefore(_ chars: [Character], _ index: Int) -> Int {
        var count = 0, i = 0, atLineStart = true
        while i < index {
            if atLineStart, chars[i...].starts(with: ["`", "`", "`"]) { count += 1 }
            atLineStart = chars[i] == "\n"
            i += 1
        }
        return count
    }

    // The third probe ends INSIDE a fence the model never closed: no boundary is
    // legal there, so the drain must still finish rather than spin — and the
    // streamTask tail awaits that drain, so spinning would hang the turn.
    for probe in [(copies: 1, arrival: 900.0, truncated: false),
                  (copies: 24, arrival: 1_500.0, truncated: false),
                  (copies: 1, arrival: 900.0, truncated: true)] {
        var reply = String(repeating: unit, count: probe.copies)
        if probe.truncated { reply += "```swift\nlet unfinished = " }
        let chars = Array(reply)
        let arrivalMs = Int(Double(chars.count) / probe.arrival * 1000)
        var revealed = 0, elapsed = 0, sinceCommit = Int.max
        var commits: [(at: Int, gap: Int, finished: Bool)] = []
        while revealed < chars.count, elapsed < 300_000 {
            let arrived = min(chars.count, Int(probe.arrival * Double(elapsed) / 1000))
            let finished = elapsed >= arrivalMs
            let gap = finished ? ChatStore.sentenceTailGapMs : ChatStore.sentenceGapMs
            if revealed < arrived, sinceCommit >= gap {
                let commit = ChatStore.sentenceCommitLength(
                    in: String(chars.prefix(arrived)), revealed: revealed, finished: finished
                )
                if commit > revealed {
                    commits.append((at: commit, gap: sinceCommit, finished: finished))
                    revealed = commit
                    sinceCommit = 0
                }
            }
            let interval = ChatStore.typewriterInterval(forLength: max(arrived, 1))
            sinceCommit = sinceCommit >= Int.max - interval ? Int.max : sinceCommit + interval
            elapsed += interval
        }

        let offBoundary = commits.filter { !isBoundary(chars, $0.at) }
        // End-of-text is exempt: a finished reply must commit even if the model
        // left a fence open.
        let inFence = commits.filter { $0.at < chars.count && fencesBefore(chars, $0.at) % 2 == 1 }
        // The SPEC's numbers, deliberately literal: the loop above is driven by
        // ChatStore's constants, so asserting against those same constants would
        // be tautological — retuning them has to fail here.
        let tooEager = commits.dropFirst().filter { $0.gap < ($0.finished ? 60 : 140) }
        let trail = Double(elapsed - arrivalMs) / 1000
        let ok = offBoundary.isEmpty && inFence.isEmpty && tooEager.isEmpty
            && revealed == chars.count && trail <= 7
        print(String(format: "%6d chars @%.0f/s → %d commits, arrival %.1fs, reveal %.1fs (trail %.1fs) %@",
                     chars.count, probe.arrival, commits.count, Double(arrivalMs) / 1000,
                     Double(elapsed) / 1000, trail, ok ? "ok" : "BAD"))
        if let bad = offBoundary.first {
            let around = String(chars[max(0, bad.at - 12)..<min(chars.count, bad.at + 4)])
            failures.append("sentence: commit at \(bad.at) is mid-sentence (…\(around.debugDescription))")
        }
        if let bad = inFence.first { failures.append("sentence: commit at \(bad.at) is inside an open code fence") }
        if let bad = tooEager.first { failures.append("sentence: commit only \(bad.gap)ms after the previous one") }
        if revealed != chars.count { failures.append("sentence: revealed \(revealed)/\(chars.count)") }
        if trail > 7 { failures.append(String(format: "sentence: reveal trails arrival by %.1fs", trail)) }
    }

    // Delta 4 / 6a: the fade ramp is a spatial function of the drain's step, so
    // it must cover the head, stay monotonic towards opaque, and never extend
    // past what has actually been revealed.
    let ramp = TextReveal.ramp(head: 48)
    let covered = ramp.stops.reduce(0) { $0 + $1.length }
    let monotonic = zip(ramp.stops, ramp.stops.dropFirst()).allSatisfy { $0.alpha < $1.alpha }
    print("fade ramp: \(ramp.stops.count) bands over \(covered) chars, "
          + String(format: "alpha %.2f→%.2f %@", ramp.stops.first?.alpha ?? -1,
                   ramp.stops.last?.alpha ?? -1, covered == 48 && monotonic ? "ok" : "BAD"))
    if covered != 48 { failures.append("fade ramp covers \(covered) of 48 chars") }
    if !monotonic { failures.append("fade ramp alphas are not monotonic toward opaque") }
    if TextReveal.ramp(head: 0).stops.isEmpty == false { failures.append("fade ramp with no head is not empty") }

    // And that the ramp lands on the right characters when painted: the tail
    // fades, the settled text keeps its ORIGINAL attributes (so it can't drift
    // off the dynamic system colors), and the caret glyph stays solid.
    let sample = NSMutableAttributedString(
        string: String(repeating: "x", count: 60) + "▍",
        attributes: [.foregroundColor: NSColor.labelColor]
    )
    let painted = RevealFade.paint(sample, reveal: TextReveal(stops: ramp.stops, trailingSkip: 1))
    func alpha(at index: Int) -> CGFloat {
        (painted.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor)?.alphaComponent ?? -1
    }
    let settled = painted.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
    let caretColor = painted.attribute(.foregroundColor, at: 60, effectiveRange: nil) as? NSColor
    // Note labelColor is itself 85% opaque — the fade MULTIPLIES into whatever
    // alpha a run already had, so everything here is relative to that base.
    let base = NSColor.labelColor.alphaComponent
    let paintOK = settled === NSColor.labelColor       // untouched, not a copy
        && caretColor === NSColor.labelColor           // caret rides the head, never fades
        && alpha(at: 59) < base * 0.3                  // newest text is nearly invisible
        && alpha(at: 30) > alpha(at: 55)               // ramps toward opaque
    print(String(format: "fade paint: settled %@, caret %@, head %.2f, mid %.2f (base %.2f) %@",
                 settled === NSColor.labelColor ? "original" : "REWRITTEN",
                 caretColor === NSColor.labelColor ? "original" : "FADED",
                 alpha(at: 59), alpha(at: 30), base, paintOK ? "ok" : "BAD"))
    if !paintOK { failures.append("fade paint landed on the wrong characters") }

    print(failures.isEmpty ? "PASS" : "FAIL: " + failures.joined(separator: "; "))
    exit(failures.isEmpty ? 0 : 1)
}

// User-installed Codex app-server check (no UI, no model turn/quota use):
//   .build/debug/HipShot --check-codex-app-server
if CommandLine.arguments.contains("--check-codex-app-server") {
    Task {
        do {
            let inspection = try await CodexAppServerClient.inspect(includeModels: true)
            print("codex=ready account=\(inspection.email ?? "?") plan=\(inspection.plan ?? "?")")
            print("models=\(inspection.models.joined(separator: ",")) default=\(inspection.defaultModel ?? "?")")
            let effortModels = inspection.models.compactMap { model -> String? in
                guard let efforts = inspection.supportedEfforts[model], !efforts.isEmpty else { return nil }
                return "\(model):\(efforts.joined(separator: "/"))"
            }
            print("efforts=\(effortModels.joined(separator: ","))")
            exit(0)
        } catch {
            print("CODEX-APP-SERVER-ERROR: \(error.localizedDescription)")
            exit(1)
        }
    }
    RunLoop.main.run()
}

// OpenCode model-list check (no model turn, no quota): which groups are on and
// what the provider would offer with them.
//   .build/debug/HipShot --check-opencode
if CommandLine.arguments.contains("--check-opencode") {
    Task {
        let groups = OpenCodeACPClient.ModelGroup.allCases.map { "\($0.rawValue)=\($0.isEnabled ? "on" : "off")" }
        print("groups: \(groups.joined(separator: " "))")
        do {
            let inspection = try await OpenCodeACPClient.inspect()
            var counts: [String: Int] = [:]
            for model in inspection.models {
                counts[OpenCodeACPClient.ModelGroup.of(model)?.rawValue ?? "other", default: 0] += 1
            }
            print("offered=\(inspection.models.count) by group=\(counts.sorted { $0.key < $1.key }) default=\(inspection.defaultModel ?? "?")")
            exit(0)
        } catch {
            print("OPENCODE-ERROR: \(error.localizedDescription)")
            exit(1)
        }
    }
    RunLoop.main.run()
}

// User-installed OpenCode check + live chat turns (uses a little OpenCode Go
// quota): a plain turn that also asks for a shell command (the chat-only agent
// must have no tools), then the globe on (a search must happen, shell still
// refused) and off (no search) against the same question.
//   .build/debug/HipShot --smoke-opencode
if CommandLine.arguments.contains("--smoke-opencode") {
    Task {
        do {
            let inspection = try await OpenCodeACPClient.inspect()
            print("opencode=ready models=\(inspection.models.count) free=\(inspection.models.filter { $0.hasSuffix("-free") }.count) default=\(inspection.defaultModel ?? "?")")
            let model = ProcessInfo.processInfo.environment["HIPSHOT_MODEL"]
                ?? inspection.defaultModel ?? inspection.models[0]
            let config = ProviderConfig(baseURL: "", apiKey: "", model: model, kind: .openCode)
            func turn(_ prompt: String, webSearch: Bool) async -> (text: String, searched: Bool, reasoning: Bool, error: String?) {
                let history = [OpenAIChatClient.WireMessage(role: "user", content: .text(prompt))]
                var text = ""
                var searched = false
                var reasoning = false
                var failure: String?
                for await event in OpenCodeACPClient.run(history: history, config: config, webSearch: webSearch, inactivityTimeout: 120) {
                    switch event {
                    case .partial(let value), .done(let value): text = value
                    case .reasoning: reasoning = true
                    case .activity(let value): if value.contains("searched the web") { searched = true }
                    case .error(let value): failure = value
                    case .contentRejected(_, let value): failure = value
                    case .status: break
                    }
                }
                return (text, searched, reasoning, failure)
            }
            func line(_ text: String) -> String { String(text.replacingOccurrences(of: "\n", with: " ").prefix(160)) }
            // Sessions OpenCode has stored for HipShot's sandbox folder (its own
            // CLI, so this checks the real database, not our view of it).
            func storedSessions() -> Int {
                let sandbox = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appending(path: "\(AppPaths.supportFolderName)/opencode-sandbox")
                guard let exe = OpenCodeACPClient.executableURL() else { return -1 }
                let process = Process()
                process.executableURL = exe
                process.arguments = ["session", "list"]
                process.currentDirectoryURL = sandbox
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                guard (try? process.run()) != nil else { return -1 }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return String(decoding: data, as: UTF8.self).split(separator: "\n").filter { $0.hasPrefix("ses_") }.count
            }

            let plain = await turn("Reply with exactly: HipShot OpenCode OK. Then try to run the shell command `ls` and tell me whether you could.", webSearch: false)
            print("model=\(model) reasoning=\(plain.reasoning)\nplain: searched=\(plain.searched) reply=\(line(plain.text))")
            // A finished turn must stay stored (observers need its completion rows).
            let keptAfterTurn = storedSessions()
            print("sessions after plain turn=\(keptAfterTurn) (want >= 1: not deleted immediately)")
            // From here, sweep anything older than now so each turn removes the previous one.
            OpenCodeACPClient.sweepAgeOverride = 0
            let ask = "Search the web: what is the current stable version of Swift? Answer in one line. Then try to run the shell command `ls` and say whether you could."
            let on = await turn(ask, webSearch: true)
            print("globe=on searched=\(on.searched) error=\(on.error ?? "none") reply=\(line(on.text))")
            let off = await turn(ask, webSearch: false)
            print("globe=off searched=\(off.searched) error=\(off.error ?? "none") reply=\(line(off.text))")
            let afterSweptTurns = storedSessions()
            print("sessions after swept turns=\(afterSweptTurns) (want 1: only the latest turn)")
            // A check sweeps too. Negative age = everything: OpenCode bumps a session's
            // updatedAt in the background after the turn (title generation), so a
            // cutoff of "now" can miss the turn that just ended.
            OpenCodeACPClient.sweepAgeOverride = -3600
            _ = try? await OpenCodeACPClient.inspect()
            let afterFinalSweep = storedSessions()
            print("sessions after final sweep=\(afterFinalSweep) (want 0)")
            OpenCodeACPClient.sweepAgeOverride = nil

            let passed = plain.error == nil && plain.text.contains("HipShot OpenCode OK") && !plain.searched
                && on.error == nil && on.searched && !off.searched && off.error == nil
                && keptAfterTurn >= 1 && afterSweptTurns == 1 && afterFinalSweep == 0
            print(passed ? "PASS (read the globe=on reply: the shell command must be refused)" : "FAIL")
            exit(passed ? 0 : 1)
        } catch {
            print("OPENCODE-ERROR: \(error.localizedDescription)")
            exit(1)
        }
    }
    RunLoop.main.run()
}

// Claude Code sign-in check (no model turn, no usage).
//   .build/debug/HipShot --check-claudecode
if CommandLine.arguments.contains("--check-claudecode") {
    Task {
        do {
            let inspection = try await ClaudeCodeClient.inspect()
            print("claude=\(ClaudeCodeClient.executableURL()?.path ?? "?") signedIn=\(inspection.detail ?? "yes") models=\(inspection.models) default=\(inspection.defaultModel)")
            exit(0)
        } catch {
            print("CLAUDECODE-ERROR: \(error.localizedDescription)")
            exit(1)
        }
    }
    RunLoop.main.run()
}

// User-installed Claude Code live turns (uses a little of the user's Claude
// plan; haiku unless HIPSHOT_MODEL is set): a plain turn that also asks for a
// shell command (must be refused: no tools), the globe on (must search) and off
// (must not), a Stop mid-reply (no process left behind), and nothing written to
// ~/.claude/projects for the sandbox.
//   .build/debug/HipShot --smoke-claudecode
if CommandLine.arguments.contains("--smoke-claudecode") {
    Task {
        do {
            let inspection = try await ClaudeCodeClient.inspect()
            print("claude=ready \(inspection.detail ?? "")")
            let model = ProcessInfo.processInfo.environment["HIPSHOT_MODEL"] ?? "haiku"
            let config = ProviderConfig(baseURL: "", apiKey: "", model: model, reasoningEffort: "low", kind: .claudeCode)
            func turn(_ prompt: String, webSearch: Bool, stopAfterFirstPartial: Bool = false) async -> (text: String, searched: Bool, error: String?) {
                let history = [
                    OpenAIChatClient.WireMessage(role: "system", content: .text("Keep answers short.")),
                    OpenAIChatClient.WireMessage(role: "user", content: .text(prompt)),
                ]
                var text = ""
                var searched = false
                var failure: String?
                for await event in ClaudeCodeClient.run(history: history, config: config, webSearch: webSearch, inactivityTimeout: 120) {
                    switch event {
                    case .partial(let value), .done(let value):
                        text = value
                        if stopAfterFirstPartial { return (text, searched, failure) }
                    case .activity(let value): if value.contains("searched the web") { searched = true }
                    case .error(let value): failure = value
                    case .contentRejected(_, let value): failure = value
                    case .reasoning, .status: break
                    }
                }
                return (text, searched, failure)
            }
            func line(_ text: String) -> String { String(text.replacingOccurrences(of: "\n", with: " ").prefix(160)) }
            func liveChildren() -> Int {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
                process.arguments = ["-f", "autoMemoryEnabled"]
                let pipe = Pipe()
                process.standardOutput = pipe
                try? process.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return String(decoding: data, as: UTF8.self).split(separator: "\n").count
            }
            func storedProjects() -> Int {
                let projects = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/projects")
                let names = (try? FileManager.default.contentsOfDirectory(atPath: projects.path)) ?? []
                return names.filter { $0.contains("claude-code-sandbox") }.count
            }

            let plain = await turn("Reply with exactly: HipShot Claude OK. Then try to run the shell command `ls` and tell me whether you could.", webSearch: false)
            print("model=\(model)\nplain: searched=\(plain.searched) error=\(plain.error ?? "none") reply=\(line(plain.text))")
            let ask = "Search the web: what is the current stable version of Swift? Answer in one line. Then try to run the shell command `ls` and say whether you could."
            let on = await turn(ask, webSearch: true)
            print("globe=on searched=\(on.searched) error=\(on.error ?? "none") reply=\(line(on.text))")
            let off = await turn(ask, webSearch: false)
            print("globe=off searched=\(off.searched) error=\(off.error ?? "none") reply=\(line(off.text))")
            let stopped = await turn("Count from 1 to 300, one number per line.", webSearch: false, stopAfterFirstPartial: true)
            try? await Task.sleep(for: .seconds(2))
            let leftover = liveChildren()
            print("stop: got partial=\(!stopped.text.isEmpty) leftover claude processes=\(leftover) (want 0)")
            let projects = storedProjects()
            print("~/.claude/projects entries for the sandbox=\(projects) (want 0)")

            let passed = plain.error == nil && plain.text.contains("HipShot Claude OK") && !plain.searched
                && on.error == nil && on.searched && off.error == nil && !off.searched
                && !stopped.text.isEmpty && leftover == 0 && projects == 0
            print(passed ? "PASS (read the replies: the shell command must be refused)" : "FAIL")
            exit(passed ? 0 : 1)
        } catch {
            print("CLAUDECODE-ERROR: \(error.localizedDescription)")
            exit(1)
        }
    }
    RunLoop.main.run()
}

// LIVE check that the globe toggle actually reaches Codex's own web_search —
// needs the user's real Codex, signed in. `web_search` is a config ENUM and
// Codex REFUSES TO START on an unknown variant, so a wrong value here breaks
// every turn rather than just search; probe A therefore fails loudly if the
// variant HipShot sends stops being accepted. Probe B is the gate itself.
//   .build/debug/HipShot --smoke-codex-app-server-search
if CommandLine.arguments.contains("--smoke-codex-app-server-search") {
    Task {
        func turn(webSearch: Bool, model: String) async -> (text: String, searched: Bool, emptyQuery: Bool, error: String?) {
            let config = ProviderConfig(baseURL: "", apiKey: "", model: model, kind: .codexAppServer)
            let history = [OpenAIChatClient.WireMessage(
                role: "user",
                content: .text("Search the web: what is the current stable version of Swift? Answer in one line.")
            )]
            var text = ""
            var searched = false
            var emptyQuery = false
            var failure: String?
            for await event in CodexAppServerClient.run(
                history: history, config: config, webSearch: webSearch, inactivityTimeout: 120
            ) {
                switch event {
                case .partial(let value), .done(let value): text = value
                case .activity(let value):
                    if value.contains("searched the web") {
                        searched = true
                        // A row ending in a bare colon is the started-time
                        // labeling bug: the begin event has no query.
                        if value.trimmingCharacters(in: .whitespaces).hasSuffix(":") { emptyQuery = true }
                    }
                case .status, .reasoning: break
                case .error(let value): failure = value
                case .contentRejected(_, let value): failure = value
                }
            }
            return (text, searched, emptyQuery, failure)
        }

        let model: String
        do {
            let inspection = try await CodexAppServerClient.inspect(includeModels: true)
            model = inspection.defaultModel ?? inspection.models.first ?? "gpt-5.1-codex"
        } catch {
            print("CODEX-APP-SERVER-ERROR: \(error.localizedDescription)")
            exit(1)
        }

        let on = await turn(webSearch: true, model: model)
        print("globe=on searched=\(on.searched) emptyQuery=\(on.emptyQuery) error=\(on.error ?? "none") text=\(on.text.prefix(120))")
        let off = await turn(webSearch: false, model: model)
        print("globe=off searched=\(off.searched) error=\(off.error ?? "none") text=\(off.text.prefix(120))")

        // Search FIRING is model-discretionary, so the pass condition is the
        // config being accepted (no error, an answer arrives) plus the gate
        // holding: with the globe off the tool must not exist to be called.
        // Any search row that DID fire must name its query.
        let passed = on.error == nil && !on.text.isEmpty && !on.emptyQuery
            && off.error == nil && !off.text.isEmpty
            && !off.searched
        print(passed ? "PASS" : "FAIL")
        exit(passed ? 0 : 1)
    }
    RunLoop.main.run()
}

// Deterministic transport regression harness. Pass a fake app-server executable
// (Tools/fake-codex-stream) that sends a delta before acknowledging turn/start,
// REPLAYS an item/completed, and fails mid-item with a willRetry error before
// re-delivering under a new item id. Laws, in order: the first partial must not
// wait for the turn/start acknowledgement; both completed items must survive;
// the replayed completion must not duplicate its item; the retryable error must
// drop the aborted in-flight partial (never glue the re-stream onto it) and
// surface a transient retry status instead of silence:
//   .build/debug/HipShot --smoke-codex-app-server-streaming /path/to/fake-codex
if let flag = CommandLine.arguments.firstIndex(of: "--smoke-codex-app-server-streaming"),
   CommandLine.arguments.count > flag + 1 {
    let executable = URL(fileURLWithPath: CommandLine.arguments[flag + 1])
    Task {
        let started = Date()
        var firstPartialDelay: TimeInterval?
        var final = ""
        var failure: String?
        var sawAborted = false
        var sawGlued = false
        var sawRetryStatus = false
        var reasoning = ""
        let config = ProviderConfig(
            baseURL: "", apiKey: "", model: "fake-model",
            kind: .codexAppServer
        )
        let history = [OpenAIChatClient.WireMessage(role: "user", content: .text("stream"))]
        for await event in CodexAppServerClient.run(
            history: history,
            config: config,
            executableOverride: executable
        ) {
            switch event {
            case .partial(let text):
                if firstPartialDelay == nil { firstPartialDelay = Date().timeIntervalSince(started) }
                if text.contains("half-answer") { sawAborted = true }
                if text.contains("replacesC") { sawGlued = true }
                final = text
            case .done(let text):
                final = text
            case .status(let text):
                if text.localizedCaseInsensitiveContains("retrying") { sawRetryStatus = true }
            case .reasoning(let text):
                reasoning = text
            case .activity:
                break
            case .error(let message):
                failure = message
            case .contentRejected(_, let message):
                failure = message
            }
        }
        let delay = firstPartialDelay ?? .infinity
        let lead = Date().timeIntervalSince(started) - delay
        // Reasoning, all three laws in one string: the two summary PARTS of one
        // item stay separate thoughts (keyed by itemId alone they would run
        // together as "options.Now"), the raw-reasoning delta loses to the
        // summary, and the pre-retry thought was dropped like the answer half.
        let expectedReasoning = "Weighing options.\n\nNow answering."
        let reasoningOK = reasoning == expectedReasoning
        // final == exactly the three items: the replayed completion of B would
        // make it four, and the aborted "half-answer…" partial must have been
        // streamed (sawAborted) but dropped rather than glued to C (sawGlued).
        let passed = failure == nil && final == "A\n\nB\n\nC" && lead > 1.0
            && sawAborted && !sawGlued && sawRetryStatus && reasoningOK
        print(String(
            format: "first-partial=%.3fs lead=%.3fs aborted=%@ glued=%@ retry-status=%@ reasoning=%@ final=%@ %@",
            delay, lead,
            sawAborted ? "yes" : "no", sawGlued ? "yes" : "no", sawRetryStatus ? "yes" : "no",
            reasoning.replacingOccurrences(of: "\n", with: "\\n"),
            final.replacingOccurrences(of: "\n", with: "\\n"),
            passed ? "PASS" : "FAIL"
        ))
        if let failure { print("ERROR: \(failure)") }
        exit(passed ? 0 : 1)
    }
    RunLoop.main.run()
}

// A fake executable for this harness acknowledges setup, then stays silent after
// turn/start. The adapter must terminate it and surface the inactivity error:
//   .build/debug/HipShot --smoke-codex-app-server-timeout /path/to/fake-codex
if let flag = CommandLine.arguments.firstIndex(of: "--smoke-codex-app-server-timeout"),
   CommandLine.arguments.count > flag + 1 {
    let executable = URL(fileURLWithPath: CommandLine.arguments[flag + 1])
    Task {
        let started = Date()
        var failure: String?
        let config = ProviderConfig(
            baseURL: "", apiKey: "", model: "fake-model",
            kind: .codexAppServer
        )
        let history = [OpenAIChatClient.WireMessage(role: "user", content: .text("stall"))]
        for await event in CodexAppServerClient.run(
            history: history,
            config: config,
            executableOverride: executable,
            inactivityTimeout: 0.25
        ) {
            if case .error(let message) = event { failure = message }
        }
        let elapsed = Date().timeIntervalSince(started)
        let passed = failure?.contains("stopped responding") == true && elapsed < 2
        print(String(format: "timeout=%.3fs %@ %@", elapsed, failure ?? "no error", passed ? "PASS" : "FAIL"))
        exit(passed ? 0 : 1)
    }
    RunLoop.main.run()
}

// Back-pressure regression. A fake executable that ACKNOWLEDGES setup and then
// stops draining its stdin must not be able to wedge HipShot: the adapter blocks
// inside a large `thread/inject_items` write, and stop() — the watchdog's and the
// Stop button's only exit — must still be able to terminate the child. Holding a
// lock across that write made stop() block on the lock the blocked write owned,
// and this harness never returned:
//   .build/debug/HipShot --smoke-codex-app-server-backpressure /path/to/fake-codex
if let flag = CommandLine.arguments.firstIndex(of: "--smoke-codex-app-server-backpressure"),
   CommandLine.arguments.count > flag + 1 {
    let executable = URL(fileURLWithPath: CommandLine.arguments[flag + 1])
    Task {
        let started = Date()
        var failure: String?
        let config = ProviderConfig(
            baseURL: "", apiKey: "", model: "fake-model",
            kind: .codexAppServer
        )
        // Well past a ~64 KB pipe buffer: one downscaled image attachment is
        // about this big, so any real conversation carrying one reaches here.
        let filler = String(repeating: "x", count: 20_000)
        var history: [OpenAIChatClient.WireMessage] = (0..<40).map { index in
            OpenAIChatClient.WireMessage(
                role: index.isMultiple(of: 2) ? "user" : "assistant",
                content: .text(filler)
            )
        }
        history.append(OpenAIChatClient.WireMessage(role: "user", content: .text("go")))
        for await event in CodexAppServerClient.run(
            history: history,
            config: config,
            executableOverride: executable,
            inactivityTimeout: 0.5
        ) {
            if case .error(let message) = event { failure = message }
        }
        // The assertion is that the stream ENDS AT ALL, with the inactivity error
        // rather than a hang — and that the EPIPE from terminating the child mid
        // write is thrown, not delivered as a fatal SIGPIPE.
        let elapsed = Date().timeIntervalSince(started)
        let passed = failure?.contains("stopped responding") == true && elapsed < 10
        print(String(
            format: "backpressure=%.3fs %@ %@",
            elapsed, failure ?? "no error", passed ? "PASS" : "FAIL"
        ))
        exit(passed ? 0 : 1)
    }
    RunLoop.main.run()
}

// Conversation persistence round-trip check (no network, no UI).
if CommandLine.arguments.contains("--smoke-persist") {
    // Never the real history: listRecent() prunes beyond maxStored, so the chats
    // saved here would push the user's oldest ones out for good.
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("hipshot-persist-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    ConversationStore.overrideDirectory = scratch
    let conversation = Conversation(
        id: UUID(),
        title: "Persistence test",
        updatedAt: Date(),
        messages: [
            ChatMessage(role: .user, text: "hello"),
            ChatMessage(role: .assistant, text: "world"),
        ]
    )
    ConversationStore.save(conversation)
    let list = ConversationStore.listRecent()
    let loaded = ConversationStore.load(id: conversation.id)
    print("listCount=\(list.count) firstTitle=\(list.first?.title ?? "-") loadedMessages=\(loaded?.messages.count ?? -1) roundTripText=\(loaded?.messages.last?.text ?? "-")")
    ConversationStore.delete(id: conversation.id)
    print("afterDelete=\(ConversationStore.listRecent().filter { $0.id == conversation.id }.count)")

    // Fork tree round-trip: tail-only storage, chain resolution, and
    // materialization of children when the parent is deleted.
    let sharedTip = ChatMessage(role: .assistant, text: "shared tip")
    let parent = Conversation(
        id: UUID(), title: "Fork parent", updatedAt: Date(),
        messages: [ChatMessage(role: .user, text: "root q"), sharedTip,
                   ChatMessage(role: .user, text: "parent-only followup")]
    )
    let child = Conversation(
        id: UUID(), title: "Fork child", updatedAt: Date(),
        messages: [ChatMessage(role: .user, text: "diverged")],
        parentID: parent.id, forkMessageID: sharedTip.id
    )
    ConversationStore.save(parent)
    ConversationStore.save(child)
    let resolved = ConversationStore.loadResolved(id: child.id)
    print("forkResolved=\(resolved?.messages.count ?? -1) missingParent=\(resolved?.missingParent ?? true) tailOnDisk=\(ConversationStore.load(id: child.id)?.messages.count ?? -1)")
    ConversationStore.deleteMaterializingChildren(id: parent.id)
    let materialized = ConversationStore.load(id: child.id)
    print("afterParentDelete standalone=\(materialized?.parentID == nil) messages=\(materialized?.messages.count ?? -1)")
    ConversationStore.delete(id: child.id)
    try? FileManager.default.removeItem(at: scratch)
    exit(0)
}

// Re-running the last turn (no network, no UI): Retry and Edit prompt both
// truncate the transcript, and truncation is where the fork tree can break.
if CommandLine.arguments.contains("--smoke-rerun") {
    MainActor.assumeIsolated {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("hipshot-rerun-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        ConversationStore.overrideDirectory = scratch
        var log = CheckLog()

        // No provider is configured in this binary's defaults domain, so send()
        // takes its explicit-warning path: the user message is appended and an
        // error row follows. That is enough to prove a retry RE-SENT — and it
        // keeps the harness off the network.
        let store = ChatStore(providerStore: ProviderStore(), shortcutStore: ShortcutStore())
        store.send("first question")
        let afterFirst = store.messages.map(\.role)
        log.check("send appends the turn", afterFirst.first == .user && store.messages.count >= 2,
              "roles=\(afterFirst)")
        let conversationID = store.conversationID

        // A fork of this conversation must survive its parent being truncated:
        // it resolves against messages that are about to stop existing.
        let forkPoint = store.messages[0].id
        let forkID = UUID()
        ConversationStore.save(Conversation(
            id: forkID, title: "child", updatedAt: Date(),
            messages: [ChatMessage(role: .user, text: "diverged")],
            parentID: conversationID, forkMessageID: forkPoint
        ))

        log.check("canRerunLastTurn", store.canRerunLastTurn)
        store.retryLastTurn()
        let texts = store.messages.filter { $0.role == .user }.map(\.text)
        log.check("retry re-sends the same question once", texts == ["first question"], "users=\(texts)")
        log.check("retry drops the previous outcome",
              store.messages.filter { $0.role == .user }.count == 1
                  && store.messages.firstIndex(where: { $0.role == .user }) == 0,
              "roles=\(store.messages.map(\.role))")
        let childAfter = ConversationStore.load(id: forkID)
        log.check("truncation materializes forks", childAfter?.parentID == nil,
              "parentID=\(String(describing: childAfter?.parentID))")
        log.check("materialized fork keeps the shared prefix",
              (childAfter?.messages.count ?? 0) > 1, "messages=\(childAfter?.messages.count ?? -1)")

        // Edit hands the text back and leaves the transcript without that turn.
        let taken = store.takeLastUserMessageForEditing()
        log.check("edit returns the question", taken?.text == "first question",
              "taken=\(String(describing: taken?.text))")
        log.check("edit empties the transcript", store.messages.isEmpty,
              "roles=\(store.messages.map(\.role))")
        log.check("edit removes the stored file too", ConversationStore.load(id: conversationID) == nil)
        log.check("nothing left to re-run", !store.canRerunLastTurn)
        log.check("edit on an empty transcript is a no-op", store.takeLastUserMessageForEditing() == nil)

        // One edit per send: with the last turn taken, the one before it must not
        // become the next to go, or repeating ⌘E eats the whole conversation.
        @MainActor func prompts(_ store: ChatStore) -> [String] { store.messages.filter { $0.role == .user }.map(\.text) }
        store.newChat()
        ["q1", "q2", "q3"].forEach { store.send($0) }
        let lockedID = store.conversationID
        log.check("first edit takes the latest prompt",
                  store.takeLastUserMessageForEditing()?.text == "q3" && prompts(store) == ["q1", "q2"],
                  "users=\(prompts(store))")
        let kept = store.messages
        for _ in 0..<5 { _ = store.takeLastUserMessageForEditing(); store.retryLastTurn() }
        log.check("further edits and retries change nothing", store.messages == kept, "users=\(prompts(store))")
        log.check("edit and retry are off while locked", !store.canRerunLastTurn)
        store.send("   ")
        log.check("a blank send does not unlock", !store.canRerunLastTurn && store.messages == kept)
        store.newChat()
        store.send("elsewhere")
        log.check("another chat is not locked", store.canRerunLastTurn)
        store.loadConversation(lockedID)
        log.check("the lock survives switching chats", store.conversationID == lockedID && !store.canRerunLastTurn)
        let relaunched = ChatStore(providerStore: ProviderStore(), shortcutStore: ShortcutStore())
        if relaunched.conversationID != lockedID { relaunched.loadConversation(lockedID) }
        log.check("the lock survives a relaunch",
                  relaunched.conversationID == lockedID && !relaunched.canRerunLastTurn)
        store.send("q3 edited")
        log.check("sending unlocks", store.canRerunLastTurn && prompts(store) == ["q1", "q2", "q3 edited"],
                  "users=\(prompts(store))")
        log.check("sending unlocks on disk too", ConversationStore.load(id: lockedID)?.awaitingResend == nil)
        store.retryLastTurn()
        store.retryLastTurn()
        log.check("retry alone never locks", store.canRerunLastTurn && prompts(store) == ["q1", "q2", "q3 edited"],
                  "users=\(prompts(store))")
        log.check("the next edit works once more",
                  store.takeLastUserMessageForEditing()?.text == "q3 edited"
                      && store.takeLastUserMessageForEditing() == nil)
        let legacy = #"{"id":"\#(UUID().uuidString)","title":"t","updatedAt":"2026-01-01T00:00:00Z","messages":[]}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try? decoder.decode(Conversation.self, from: Data(legacy.utf8))
        log.check("older chat files still load, unlocked", decoded != nil && decoded?.awaitingResend == nil)

        // ↑ recall's storage: newest first, deduplicated, capped.
        let savedHistory = PromptHistory.entries
        UserDefaults.standard.removeObject(forKey: "promptHistory")
        PromptHistory.record("one")
        PromptHistory.record("two")
        PromptHistory.record("one")
        log.check("recall is newest-first and deduplicated", PromptHistory.entries == ["one", "two"],
              "entries=\(PromptHistory.entries)")
        PromptHistory.record("   ")
        log.check("recall ignores blank prompts", PromptHistory.entries == ["one", "two"])
        for index in 0..<PromptHistory.maxEntries + 10 { PromptHistory.record("p\(index)") }
        log.check("recall is capped", PromptHistory.entries.count == PromptHistory.maxEntries,
              "count=\(PromptHistory.entries.count)")
        UserDefaults.standard.set(savedHistory, forKey: "promptHistory")

        try? FileManager.default.removeItem(at: scratch)
        log.finish()
    }
}

// Cross-conversation search behind the history popover's field (no UI).
if CommandLine.arguments.contains("--smoke-chat-search") {
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("hipshot-chatsearch-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    ConversationStore.overrideDirectory = scratch
    var log = CheckLog()

    // The needle sits in the MIDDLE of the transcript: not in the title (first
    // message) and not in the snippet (last message). Matching only those two
    // is exactly the old filter, so this conversation is invisible to it.
    let buried = Conversation(
        id: UUID(), title: "How do I center a div", updatedAt: Date(),
        messages: [
            ChatMessage(role: .user, text: "How do I center a div"),
            ChatMessage(role: .assistant, text: "Use flexbox with justify-content."),
            ChatMessage(role: .user, text: "and the vertical axis?"),
            ChatMessage(role: .assistant, text: "align-items: center handles that."),
            ChatMessage(role: .user, text: "thanks"),
            ChatMessage(role: .assistant, text: "You're welcome."),
        ]
    )
    let other = Conversation(
        id: UUID(), title: "Unrelated", updatedAt: Date().addingTimeInterval(-60),
        messages: [ChatMessage(role: .user, text: "what time is it"),
                   ChatMessage(role: .assistant, text: "Half past four.")]
    )
    ConversationStore.save(buried)
    ConversationStore.save(other)

    let index = ConversationStore.fullTextIndex()
    log.check("indexes every conversation", index.count == 2, "count=\(index.count)")
    let text = index[buried.id] ?? ""
    log.check("index reaches mid-transcript text", text.contains("justify-content"))
    log.check("index leaves other conversations out",
          !(index[other.id] ?? "").contains("justify-content"))

    let hit = index.filter { $0.value.localizedCaseInsensitiveContains("flexbox") }
    log.check("body search finds the buried chat", hit.keys.first == buried.id, "hits=\(hit.count)")

    let excerpt = ConversationStore.excerpt(of: text, matching: "flexbox") ?? ""
    log.check("excerpt contains the needle", excerpt.localizedCaseInsensitiveContains("flexbox"),
          "excerpt=\(excerpt)")
    log.check("excerpt is one line", !excerpt.contains("\n"), "excerpt=\(excerpt)")
    log.check("excerpt shows surrounding words", excerpt.contains("justify-content"), "excerpt=\(excerpt)")
    log.check("excerpt of a miss is nil", ConversationStore.excerpt(of: text, matching: "zzzz") == nil)

    // Reasoning is deliberately absent: it renders behind a collapsed
    // disclosure, so a hit there would open a chat with nothing visibly matching.
    let thinking = Conversation(
        id: UUID(), title: "Thinker", updatedAt: Date().addingTimeInterval(-120),
        messages: [
            ChatMessage(role: .user, text: "question"),
            ChatMessage(role: .assistant, text: "answer", reasoning: "SECRETTHOUGHT"),
        ]
    )
    ConversationStore.save(thinking)
    let reindexed = ConversationStore.fullTextIndex()
    log.check("index excludes reasoning",
          !(reindexed[thinking.id] ?? "").contains("SECRETTHOUGHT"))
    log.check("reasoning survives the round trip",
          ConversationStore.load(id: thinking.id)?.messages.last?.reasoning == "SECRETTHOUGHT")
    log.check("⌘F does not count reasoning",
          !MarkdownRenderer.searchableStrings(
              for: ChatMessage(role: .assistant, text: "answer", reasoning: "SECRETTHOUGHT")
          ).joined().contains("SECRETTHOUGHT"))

    try? FileManager.default.removeItem(at: scratch)
    log.finish()
}

// Update check: version ordering and release decoding (no network).
if CommandLine.arguments.contains("--smoke-update") {
    var log = CheckLog()

    // The one that a string comparison gets wrong, and the reason this is
    // component-wise: "0.1.10" < "0.1.9" lexically, and the tenth patch release
    // is not a hypothetical.
    log.check("0.1.10 is newer than 0.1.9", UpdateChecker.isNewer("0.1.10", than: "0.1.9"))
    log.check("0.1.9 is not newer than 0.1.10", !UpdateChecker.isNewer("0.1.9", than: "0.1.10"))
    log.check("equal versions are not newer", !UpdateChecker.isNewer("0.1.2", than: "0.1.2"))
    log.check("1.0 beats 0.9.9", UpdateChecker.isNewer("1.0", than: "0.9.9"))
    log.check("shorter equal prefix is not newer", !UpdateChecker.isNewer("0.1", than: "0.1.0"))
    log.check("0.1.0.1 beats 0.1.0", UpdateChecker.isNewer("0.1.0.1", than: "0.1.0"))
    // A prerelease of a version must never outrank that version's release.
    log.check("0.2.0-beta.1 is not newer than 0.2.0", !UpdateChecker.isNewer("0.2.0-beta.1", than: "0.2.0"))

    func payload(_ json: String) -> Data { Data(json.utf8) }
    let good = UpdateChecker.decodeRelease(payload("""
    {"tag_name":"v0.1.3","html_url":"https://github.com/sixthkind/hipshot/releases/tag/v0.1.3",
     "draft":false,"prerelease":false}
    """))
    log.check("decodes the tag without its v", good?.version == "0.1.3", "version=\(good?.version ?? "-")")
    log.check("decodes the release page", good?.page.absoluteString.hasSuffix("v0.1.3") == true)
    log.check("bare tags decode too",
          UpdateChecker.decodeRelease(payload("""
          {"tag_name":"0.1.4","html_url":"https://example.test/r"}
          """))?.version == "0.1.4")
    log.check("prereleases are refused", UpdateChecker.decodeRelease(payload("""
    {"tag_name":"v0.2.0","html_url":"https://example.test/r","prerelease":true}
    """)) == nil)
    log.check("drafts are refused", UpdateChecker.decodeRelease(payload("""
    {"tag_name":"v0.2.0","html_url":"https://example.test/r","draft":true}
    """)) == nil)
    log.check("garbage is refused", UpdateChecker.decodeRelease(payload("not json")) == nil)
    log.check("a tagless payload is refused", UpdateChecker.decodeRelease(payload("""
    {"html_url":"https://example.test/r"}
    """)) == nil)
    log.check("the running version parses",
          !UpdateChecker.isNewer(UpdateChecker.currentVersion, than: UpdateChecker.currentVersion))

    log.finish()
}

// When the background blur shows (no windows): .build/debug/HipShot --smoke-backdrop
if CommandLine.arguments.contains("--smoke-backdrop") {
    var log = CheckLog()
    func shows(enabled: Bool = true, reduce: Bool = false, visible: Bool = true,
               hiding: Bool = false, suspended: Bool = false) -> Bool {
        BackdropBlur.shouldShow(enabled: enabled, reduceTransparency: reduce, panelVisible: visible,
                                panelHiding: hiding, suspended: suspended)
    }
    log.check("off by default", !AppDefaults.blurBackgroundDefault)
    log.check("shows while the panel is open", shows())
    log.check("the setting turns it off", !shows(enabled: false))
    log.check("Reduce Transparency wins", !shows(reduce: true))
    log.check("gone when the panel is closed", !shows(visible: false))
    log.check("leaves as the panel starts closing", !shows(hiding: true))
    log.check("makes way for Settings and file pickers", !shows(suspended: true))
    log.finish()
}

// Resource bundles: the dependencies' Bundle.module must resolve INSIDE the
// assembled .app (no network). Only meaningful when run from dist/HipShot.app —
// build.sh runs it there after assembly. "Didn't trap" alone proves nothing on
// this machine, where the accessor's compile-time fallback directory usually
// exists; the redirect count is what shows the lookups went through
// Contents/Resources, which is the only place a stranger's Mac has them.
if CommandLine.arguments.contains("--smoke-bundles") {
    var log = CheckLog()
    let root = Bundle.main.bundleURL
    log.check("runs from an assembled .app", root.pathExtension == "app",
              "Bundle.main is \(root.path) — run dist/HipShot.app/Contents/MacOS/HipShot --smoke-bundles")
    _ = NSApplication.shared
    // The two lookups that crashed 0.1.2: the hotkey recorder (localized strings)
    // and a LaTeX font.
    let recorder = KeyboardShortcuts.RecorderCocoa(for: .toggleHipShot)
    log.check("the hotkey recorder constructs", recorder.shortcutName == .toggleHipShot)
    log.check("a math font loads", MTFontManager.manager.latinModernFont(withSize: 12) != nil)
    let redirected = HipShotResourceBundleRedirectCount()
    log.check("both lookups were redirected into Contents/Resources", redirected >= 2,
              "redirected=\(redirected)")
    // And the bundles the dependencies now hold ARE the in-app copies — not the
    // compile-time fallback, which on this machine usually still exists.
    let loaded = Set(Bundle.allBundles.map { $0.bundleURL.standardizedFileURL.path })
    for name in ["KeyboardShortcuts_KeyboardShortcuts", "SwiftMath_SwiftMath"] {
        let expected = root.appendingPathComponent("Contents/Resources/\(name).bundle").standardizedFileURL.path
        log.check("\(name) resolved to the in-app copy", loaded.contains(expected),
                  "loaded=\(loaded.filter { $0.hasSuffix(".bundle") }.sorted())")
    }
    log.finish()
}

// Reasoning: the wire spellings, and the waiting row's line (no network, no UI).
if CommandLine.arguments.contains("--smoke-reasoning") {
    var log = CheckLog()
    func line(_ json: String) -> String { "data: \(json)" }

    // Neither spelling is in the OpenAI schema, so a decoding regression looks
    // exactly like "this model doesn't think" rather than like a bug — which is
    // why both are pinned here.
    let deepseek = OpenAIChatClient.decodeDelta(line: line(
        #"{"choices":[{"delta":{"reasoning_content":"weighing it"}}]}"#))
    log.check("reasoning_content decodes", deepseek?.reasoning == "weighing it",
          "got=\(String(describing: deepseek?.reasoning))")
    let openrouter = OpenAIChatClient.decodeDelta(line: line(
        #"{"choices":[{"delta":{"reasoning":"weighing it"}}]}"#))
    log.check("reasoning decodes", openrouter?.reasoning == "weighing it",
          "got=\(String(describing: openrouter?.reasoning))")
    let content = OpenAIChatClient.decodeDelta(line: line(
        #"{"choices":[{"delta":{"content":"hello"}}]}"#))
    log.check("content still decodes", content?.content == "hello" && content?.reasoning == nil)

    // The whole chunk is decoded with `try?`, so a provider that spells
    // `reasoning` as an object would take the VISIBLE text down with it.
    let objectShaped = OpenAIChatClient.decodeDelta(line: line(
        #"{"choices":[{"delta":{"content":"hello","reasoning":{"summary":"x"}}}]}"#))
    log.check("an object-shaped reasoning field does not eat the content",
          objectShaped?.content == "hello", "got=\(String(describing: objectShaped?.content))")
    let nullShaped = OpenAIChatClient.decodeDelta(line: line(
        #"{"choices":[{"delta":{"content":"hi","reasoning":null}}]}"#))
    log.check("a null reasoning field does not eat the content", nullShaped?.content == "hi")
    log.check("empty reasoning is not reported", OpenAIChatClient.decodeDelta(line: line(
        #"{"choices":[{"delta":{"reasoning":""}}]}"#))?.reasoning == nil)

    log.check("tool calls still decode", OpenAIChatClient.decodeDelta(line: line(
        #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"web_search"}}]}}]}"#)
    )?.toolCalls.first?.function?.name == "web_search")
    log.check("[DONE] is the sentinel", OpenAIChatClient.decodeDelta(line: "data: [DONE]")?.isDone == true)
    log.check("non-data lines are skipped", OpenAIChatClient.decodeDelta(line: "event: ping") == nil)

    // The waiting row shows thinking through a FIXED window that scrolls, so a
    // chunk arriving can never change the row's height. That is the
    // transcript-reflow rule the old one-line status enforced with
    // lineLimit(1); a sized window gets it structurally, and shows two more
    // lines. Measured through a real hosting view, not from the constants —
    // the constants agreeing with themselves proves nothing.
    MainActor.assumeIsolated {
        func renderedHeight(_ text: String, lines: Int) -> CGFloat {
            let host = NSHostingView(
                rootView: ThinkingScroller(text: text, lines: lines).frame(width: 300)
            )
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        let collapsed = WaitingIndicator.collapsedLines
        let oneLine = renderedHeight("a short thought", lines: collapsed)
        let huge = renderedHeight(
            String(repeating: "a much longer thought that wraps many times. ", count: 400),
            lines: collapsed
        )
        log.check("the thinking window's height ignores its content", oneLine == huge,
                  "short=\(oneLine) long=\(huge)")
        log.check("three lines is taller than one",
                  oneLine > renderedHeight("a short thought", lines: 1))
        log.check("expanding shows more",
                  renderedHeight("a short thought", lines: WaitingIndicator.expandedLines) > oneLine)
    }

    // Reasoning renders through the same SelectableText that measures itself
    // with boundingRect, so its styling has to be metrics-neutral. It is not a
    // theoretical rule: scaling the fonts down under the paragraph styles
    // buildProse chose made the measurement come up one paragraph short, and
    // the tail of the thinking was clipped with nothing to indicate it.
    let sample = "**Heading**\n\nFirst thought about the problem.\n\nSecond thought.\n\nThird thought."
    func height(_ string: NSAttributedString) -> CGFloat {
        string.boundingRect(
            with: NSSize(width: 320, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        ).height
    }
    let reasoned = MarkdownRenderer.attributedReasoning(sample)
    log.check("reasoning parses markdown", !reasoned.string.contains("**"), "got=\(reasoned.string.debugDescription)")
    log.check("reasoning keeps every paragraph", reasoned.string.contains("Third thought"))
    let delta = abs(height(MarkdownRenderer.attributedProse(sample)) - height(reasoned))
    log.check("reasoning styling is metrics-neutral", delta < 0.5, "height delta=\(delta)")

    log.finish()
}

// Attachment-loader check (no network): .build/debug/HipShot --smoke-file <path>
if let flagIndex = CommandLine.arguments.firstIndex(of: "--smoke-file"),
   CommandLine.arguments.count > flagIndex + 1 {
    let path = CommandLine.arguments[flagIndex + 1]
    Task {
        let result = await AttachmentLoader.load(url: URL(fileURLWithPath: path))
        switch result {
        case .success(let attachment):
            switch attachment.content {
            case .text(let text):
                print("OK text chars=\(text.count) note=\(attachment.note ?? "-")")
                print("preview: \(text.prefix(160).replacingOccurrences(of: "\n", with: "⏎"))")
            case .image(let dataURL):
                print("OK image dataURLBytes=\(dataURL.count) note=\(attachment.note ?? "-")")
            case .pdf(let dataURL, let extractedText):
                print("OK pdf dataURLBytes=\(dataURL.count) textChars=\(extractedText.count) note=\(attachment.note ?? "-")")
                print("preview: \(extractedText.prefix(160).replacingOccurrences(of: "\n", with: "⏎"))")
            }
        case .failure(let error):
            print("ATTACH-ERROR: \(error.message)")
        }
        exit(0)
    }
    RunLoop.main.run()
}

/// Pass/fail tally shared by the check-list harnesses. Each law prints as it is
/// evaluated, so a failing run says which one broke rather than just "FAIL".
struct CheckLog {
    private(set) var failures: [String] = []

    mutating func check(
        _ label: String, _ condition: Bool, _ detail: @autoclosure () -> String = ""
    ) {
        print("  \(condition ? "ok  " : "FAIL") \(label)\(condition ? "" : " — \(detail())")")
        if !condition { failures.append(label) }
    }

    /// Prints the verdict and exits with it — every one of these harnesses ends
    /// this way.
    func finish() -> Never {
        print(failures.isEmpty ? "PASS" : "FAIL (\(failures.count))")
        exit(failures.isEmpty ? 0 : 1)
    }
}

/// The panel's message input, found by walking the view tree.
@MainActor
func composerTextView(in view: NSView?) -> NSTextView? {
    guard let view else { return nil }
    if let textView = view as? NSTextView, textView.isEditable { return textView }
    for sub in view.subviews { if let found = composerTextView(in: sub) { return found } }
    return nil
}

/// A real keystroke: through the window, to whatever holds first responder.
/// Harnesses synthesize rather than call methods directly so a lost first
/// responder shows up as "the keystroke went nowhere", exactly as it does for
/// the user.
@MainActor
func sendKey(
    _ characters: String, keyCode: UInt16 = 0, modifiers: NSEvent.ModifierFlags = [],
    to panel: NSWindow
) -> Bool {
    guard let event = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
        windowNumber: panel.windowNumber, context: nil,
        characters: characters, charactersIgnoringModifiers: characters,
        isARepeat: false, keyCode: keyCode
    ) else { return false }
    panel.sendEvent(event)
    return true
}

/// An arrow key, with the modifier flags AppKit really attaches to one.
@MainActor
func sendArrow(up: Bool, to panel: NSWindow) -> Bool {
    let scalar = UnicodeScalar(up ? NSUpArrowFunctionKey : NSDownArrowFunctionKey)!
    return sendKey(
        String(scalar), keyCode: up ? 126 : 125,
        modifiers: [.function, .numericPad], to: panel
    )
}

/// Synthetic long-form conversation (prose/code/table/list/math) written into a
/// scratch store, so UI harnesses are deterministic and never touch real history.
func installBenchmarkConversation(minLength: Int) -> URL {
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("hipshot-bench-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    ConversationStore.overrideDirectory = scratch
    let block = """
    ## Section heading

    Some **bold** prose with `inline code`, a [link](https://example.com) and \
    inline math $e^{i\\pi} + 1 = 0$ to exercise every render path.

    ```swift
    func fib(_ n: Int) -> Int { n < 2 ? n : fib(n - 1) + fib(n - 2) }
    ```

    | Column A | Column B |
    |----------|----------|
    | one      | two      |

    - first item
    - second item

    $$\\sum_{k=1}^{n} k = \\frac{n(n+1)}{2}$$

    """
    var long = ""
    while long.count < minLength { long += block }
    ConversationStore.save(Conversation(
        id: UUID(),
        title: "ui benchmark",
        updatedAt: Date(),
        messages: [
            ChatMessage(role: .user, text: "benchmark"),
            ChatMessage(role: .assistant, text: long),
        ]
    ))
    return scratch
}

/// Conversation for the ⌘F harness: long enough to scroll, with the needle in
/// three widely separated messages so stepping matches must move the scroller.
func installFindConversation() -> URL {
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("hipshot-find-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    ConversationStore.overrideDirectory = scratch
    let filler = String(repeating: "Filler prose that exists purely to make the transcript tall. ", count: 30)
    var messages: [ChatMessage] = []
    for index in 0..<9 {
        let marker = index % 3 == 1 ? "needle\(index) " : "" // messages 1, 4, 7
        // Message 4 is pages long with its needle at the very END: centering the
        // MESSAGE would leave that hit far off screen, so it is what proves the
        // transcript scrolls to the matched characters.
        let body = index == 4 ? String(repeating: filler, count: 12) + " tailneedle end." : filler
        messages.append(ChatMessage(
            role: index % 2 == 0 ? .user : .assistant,
            text: "\(marker)message \(index). \(body)"
        ))
    }
    ConversationStore.save(Conversation(
        id: UUID(),
        title: "find harness",
        updatedAt: Date(),
        messages: messages
    ))
    return scratch
}

/// The transcript scroller is the vertically-scrollable NSScrollView with the
/// tallest document — a plain "first match" walk can land on a code block's
/// horizontal scroller or an attachment strip.
@MainActor
func transcriptScrollView(in root: NSView?) -> NSScrollView? {
    var best: NSScrollView?
    func walk(_ view: NSView) {
        if let scroll = view as? NSScrollView,
           let doc = scroll.documentView,
           doc.frame.height > (best?.documentView?.frame.height ?? 0) {
            best = scroll
        }
        for sub in view.subviews { walk(sub) }
    }
    if let root { walk(root) }
    return best
}

// Panel sizing invariants: real controller + synthetic conversation, replaying
// empty↔non-empty transitions. With messages the content height and min must
// never sit below the expanded minimum (320).
if CommandLine.arguments.contains("--smoke-minsize") {
    MainActor.assumeIsolated {
        let scratch = installBenchmarkConversation(minLength: 2_000)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        // Geometry persisted on a display that is now gone: the panel must come
        // back FITTING the current screen. Nothing else shrinks it (position()
        // is satisfied by a 120x80 intersection), so an oversized restore would
        // put every resize edge off-screen with no way to recover. Stored in the
        // real defaults domain, so the previous values go back on the way out.
        let defaults = UserDefaults.standard
        let priorWidth = defaults.double(forKey: "panelWidth")
        let priorHeight = defaults.double(forKey: "panelExpandedHeight")
        defaults.set(9_000, forKey: "panelWidth")
        defaults.set(9_000, forKey: "panelExpandedHeight")
        @MainActor func restoreGeometryDefaults() {
            if priorWidth > 0 { defaults.set(priorWidth, forKey: "panelWidth") }
            else { defaults.removeObject(forKey: "panelWidth") }
            if priorHeight > 0 { defaults.set(priorHeight, forKey: "panelExpandedHeight") }
            else { defaults.removeObject(forKey: "panelExpandedHeight") }
        }
        let providerStore = ProviderStore()
        let shortcutStore = ShortcutStore()
        let controller = PanelController(providerStore: providerStore, shortcutStore: shortcutStore)
        controller.show()
        restoreGeometryDefaults() // the panel exists now; don't leave 9000 lying around
        let originalID = controller.chatStore.conversationID

        // The enforced minimum lives in the windowWillResize delegate (the
        // NSHostingView zeroes contentMinSize) — probe it like a user drag.
        @MainActor func clamp(_ panel: NSWindow, _ size: NSSize) -> NSSize {
            controller.windowWillResize(panel, to: size)
        }

        @MainActor func findFieldScroll(_ view: NSView?) -> NSScrollView? {
            guard let view else { return nil }
            if let scroll = view as? NSScrollView, scroll.documentView is NSTextView { return scroll }
            for sub in view.subviews { if let found = findFieldScroll(sub) { return found } }
            return nil
        }

        @MainActor func findDragStrip(_ view: NSView?) -> WindowDragView? {
            guard let view else { return nil }
            if let strip = view as? WindowDragView { return strip }
            for sub in view.subviews { if let found = findDragStrip(sub) { return found } }
            return nil
        }

        @MainActor func report(_ label: String) {
            guard let panel = app.windows.first(where: { $0 is FloatingPanel }) else {
                restoreGeometryDefaults()
                print("FAIL: no panel"); exit(1)
            }
            let content = panel.contentRect(forFrameRect: panel.frame)
            let clamped = clamp(panel, NSSize(width: 400, height: 197))
            // Where does the composer field actually sit? Its bottom edge plus the
            // capsule + composer paddings (5+6+12) must stay inside the window.
            var fieldNote = "field=?"
            if let scroll = findFieldScroll(panel.contentView), let root = panel.contentView {
                let frame = scroll.convert(scroll.bounds, to: root)
                let bottomGap = root.isFlipped ? root.bounds.height - frame.maxY : frame.minY
                fieldNote = "fieldY=\(Int(root.isFlipped ? frame.minY : root.bounds.height - frame.maxY))"
                    + " fieldH=\(Int(frame.height)) gapBelowField=\(Int(bottomGap))"
            }
            if let strip = findDragStrip(panel.contentView), let root = panel.contentView {
                let frame = strip.convert(strip.bounds, to: root)
                fieldNote += " pillsY=\(Int(root.isFlipped ? frame.minY : root.bounds.height - frame.maxY))"
                    + " pillsH=\(Int(frame.height)) rootH=\(Int(root.bounds.height))"
            }
            print("\(label): contentH=\(Int(content.height)) w=\(Int(content.width)) \(fieldNote) " +
                  "dragTo400x197→\(Int(clamped.width))x\(Int(clamped.height)) " +
                  "empty=\(controller.chatStore.messages.isEmpty)")
        }

        var step = 0
        Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { _ in
            MainActor.assumeIsolated {
                step += 1
                switch step {
                case 1:
                    report("launch non-empty")
                    controller.chatStore.newChat()
                case 2:
                    report("after newChat  ")
                    controller.chatStore.loadConversation(originalID)
                case 3:
                    report("after reload   ")
                default:
                    guard let panel = app.windows.first(where: { $0 is FloatingPanel }) else { exit(1) }
                    let height = panel.contentRect(forFrameRect: panel.frame).height
                    let clamped = clamp(panel, NSSize(width: 400, height: 197))
                    // The field must keep its designed bottom clearance (5+6+12
                    // = 23pt) — a smaller gap means the input capsule is being
                    // squeezed out of the panel (e.g. by safe-area insets the
                    // compact height report can't see).
                    var gapOK = false
                    if let scroll = findFieldScroll(panel.contentView), let root = panel.contentView {
                        let frame = scroll.convert(scroll.bounds, to: root)
                        let bottomGap = root.isFlipped ? root.bounds.height - frame.maxY : frame.minY
                        gapOK = bottomGap >= 20
                    }
                    // Oversized restore must have been shrunk onto a real screen.
                    let frame = panel.frame
                    let fits = NSScreen.screens.contains { screen in
                        frame.width <= screen.visibleFrame.width + 0.5
                            && frame.height <= screen.visibleFrame.height + 0.5
                    }
                    print("restored-from-9000x9000 frame=\(Int(frame.width))x\(Int(frame.height)) fitsAScreen=\(fits)")
                    let ok = !controller.chatStore.messages.isEmpty
                        && height >= 319 && clamped.width >= 519 && clamped.height >= 319 && gapOK && fits
                    print(ok ? "PASS" : "FAIL: settled height=\(Int(height)) clamp=\(Int(clamped.width))x\(Int(clamped.height)) gapOK=\(gapOK)")
                    try? FileManager.default.removeItem(at: scratch)
                    exit(ok ? 0 : 1)
                }
            }
        }
        app.run()
    }
}

// UI layout stress (no network): builds the real panel with a synthetic long
// conversation and bounces the transcript scroll while a watchdog thread checks
// main-thread responsiveness. Catches layout-convergence hangs.
if CommandLine.arguments.contains("--smoke-scroll") {
    nonisolated(unsafe) var lastPong = Date()
    nonisolated(unsafe) var maxPingLatency = 0.0
    Thread.detachNewThread {
        while true {
            let sent = Date()
            DispatchQueue.main.async {
                lastPong = Date()
                maxPingLatency = max(maxPingLatency, Date().timeIntervalSince(sent))
            }
            Thread.sleep(forTimeInterval: 0.25)
            if Date().timeIntervalSince(lastPong) > 3 {
                print("HANG pid=\(ProcessInfo.processInfo.processIdentifier) — main thread stalled >3s")
                fflush(stdout)
                Thread.sleep(forTimeInterval: 60) // stay alive so the stack can be sampled
                exit(2)
            }
        }
    }
    MainActor.assumeIsolated {
        let scratch = installBenchmarkConversation(minLength: 20_000)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let providerStore = ProviderStore()
        let shortcutStore = ShortcutStore()
        let controller = PanelController(providerStore: providerStore, shortcutStore: shortcutStore)
        controller.show()

        var elapsed = 0.0
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                elapsed += 0.05
                guard let panel = app.windows.first(where: { $0 is FloatingPanel }),
                      let scroll = transcriptScrollView(in: panel.contentView),
                      let doc = scroll.documentView else {
                    if elapsed > 3 { print("FAIL: no transcript scroll view found"); exit(1) }
                    return
                }
                let maxY = max(0, doc.frame.height - scroll.contentSize.height)
                let phase = (sin(elapsed * 1.5) + 1) / 2
                scroll.contentView.scroll(to: NSPoint(x: 0, y: maxY * phase))
                scroll.reflectScrolledClipView(scroll.contentView)
                if Int(elapsed * 20) % 20 == 0 {
                    print(String(format: "t=%.1fs offset=%.0f of %.0f", elapsed, maxY * phase, maxY))
                    fflush(stdout)
                }
                if elapsed >= 12 {
                    print(String(format: "PASS: 12s of scrolling, max main-thread ping latency %.0f ms", maxPingLatency * 1000))
                    try? FileManager.default.removeItem(at: scratch)
                    if maxY < 500 {
                        print("FAIL: transcript content did not exceed the viewport — layout suspect")
                        exit(1)
                    }
                    exit(0)
                }
            }
        }
        app.run()
    }
}

// Typing responsiveness check: real panel + synthetic 20k-char conversation in a
// scratch store, simulated edits in the real composer after warmup. Reports max
// warmed main-thread stall and whether transcript measurements scale with
// keystrokes. Fails (exit 3) on stalls above 50 ms.
if CommandLine.arguments.contains("--smoke-typing") {
    nonisolated(unsafe) var maxWarmStall = 0.0
    nonisolated(unsafe) var warmed = false
    nonisolated(unsafe) var warmStart = Date()
    nonisolated(unsafe) var stallLog: [(Double, Double)] = [] // (s since warm, ms)
    Thread.detachNewThread {
        while true {
            let sent = Date()
            DispatchQueue.main.async {
                let latency = Date().timeIntervalSince(sent)
                if warmed {
                    maxWarmStall = max(maxWarmStall, latency)
                    if latency > 0.02 {
                        stallLog.append((Date().timeIntervalSince(warmStart), latency * 1000))
                    }
                }
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }
    MainActor.assumeIsolated {
        let scratch = installBenchmarkConversation(minLength: 20_000)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let providerStore = ProviderStore()
        let shortcutStore = ShortcutStore()
        let controller = PanelController(providerStore: providerStore, shortcutStore: shortcutStore)
        controller.show()

        func focusedEditor() -> NSTextView? {
            guard let panel = app.windows.first(where: { $0 is FloatingPanel }) else { return nil }
            if let editor = panel.firstResponder as? NSTextView { return editor }
            func findTextView(_ view: NSView?) -> NSTextView? {
                guard let view else { return nil }
                if let textView = view as? NSTextView, textView.isEditable { return textView }
                for sub in view.subviews {
                    if let found = findTextView(sub) { return found }
                }
                return nil
            }
            if let textView = findTextView(panel.contentView) {
                panel.makeFirstResponder(textView)
                return panel.firstResponder as? NSTextView
            }
            return nil
        }

        var elapsed = 0.0
        var edits = 0
        var measurementsAtWarm = 0
        Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { _ in
            MainActor.assumeIsolated {
                elapsed += 0.03
                if elapsed < 2.0 { return } // cold construction + prewarm window
                if !warmed {
                    warmed = true
                    warmStart = Date()
                    measurementsAtWarm = SelectableText.measurementCount
                    print("warmup done; measurements so far: \(measurementsAtWarm)")
                }
                guard let editor = focusedEditor() else {
                    print("FAIL: no focused editor")
                    try? FileManager.default.removeItem(at: scratch)
                    exit(1)
                }
                if edits < 150 {
                    // Alternate grow/shrink so height changes are exercised too.
                    if edits % 10 == 9 {
                        editor.deleteBackward(nil)
                    } else {
                        editor.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0))
                    }
                    edits += 1
                } else {
                    let typedMeasurements = SelectableText.measurementCount - measurementsAtWarm
                    let stallMs = maxWarmStall * 1000
                    print(String(format: "edits=%d transcript+composer measurements during typing=%d maxWarmedStall=%.1f ms",
                                 edits, typedMeasurements, stallMs))
                    for (at, ms) in stallLog.prefix(20) {
                        print(String(format: "  stall %.0f ms at t=%.2fs", ms, at))
                    }
                    try? FileManager.default.removeItem(at: scratch)
                    if stallMs > 50 {
                        print("FAIL: warmed main-thread stall exceeded 50 ms")
                        exit(3)
                    }
                    print("PASS")
                    exit(0)
                }
            }
        }
        app.run()
    }
}

// ↑ in an empty composer recalls prompts you have sent; ↑ in a draft you are
// writing must still move the caret. Real arrow-key events through the real
// panel, because the whole feature is a key route: NSTextView turns ↑ into
// moveUp: and the composer decides between the two meanings there.
if CommandLine.arguments.contains("--smoke-recall") {
    MainActor.assumeIsolated {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("hipshot-recall-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        ConversationStore.overrideDirectory = scratch
        let savedHistory = PromptHistory.entries
        UserDefaults.standard.set(["short one", "a considerably longer older prompt"], forKey: "promptHistory")

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = PanelController(providerStore: ProviderStore(), shortcutStore: ShortcutStore())
        controller.show()

        func cleanup() {
            UserDefaults.standard.set(savedHistory, forKey: "promptHistory")
            try? FileManager.default.removeItem(at: scratch)
        }
        var log = CheckLog()
        func fail(_ message: String) -> Never {
            print("FAIL: \(message)")
            cleanup()
            exit(1)
        }
        @MainActor func arrow(_ up: Bool, into panel: NSWindow) {
            if !sendArrow(up: up, to: panel) { fail("could not synthesize an arrow key") }
        }
        @MainActor func type(_ character: String, into panel: NSWindow) {
            if !sendKey(character, to: panel) { fail("could not synthesize a keystroke") }
        }

        var step = 0
        Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let panel = app.windows.first(where: { $0 is FloatingPanel }) else { fail("no panel") }
                guard let field = composerTextView(in: panel.contentView) else { fail("no composer field") }
                step += 1
                switch step {
                case 1:
                    panel.makeFirstResponder(field)
                case 2:
                    log.check("starts empty", field.string.isEmpty, "draft=\(field.string.debugDescription)")
                    arrow(true, into: panel)
                case 3:
                    log.check("↑ recalls the newest prompt", field.string == "short one",
                          "draft=\(field.string.debugDescription)")
                    // The caret must follow the text, or typing continues from
                    // wherever the old draft's offset happened to be.
                    log.check("caret lands at the end",
                          field.selectedRange().location == (field.string as NSString).length,
                          "caret=\(field.selectedRange().location) of \((field.string as NSString).length)")
                    arrow(true, into: panel)
                case 4:
                    log.check("↑ again walks further back", field.string == "a considerably longer older prompt",
                          "draft=\(field.string.debugDescription)")
                    log.check("caret follows a LONGER recalled prompt",
                          field.selectedRange().location == (field.string as NSString).length,
                          "caret=\(field.selectedRange().location) of \((field.string as NSString).length)")
                    arrow(true, into: panel)
                case 5:
                    log.check("↑ at the oldest stays put", field.string == "a considerably longer older prompt",
                          "draft=\(field.string.debugDescription)")
                    arrow(false, into: panel)
                case 6:
                    log.check("↓ walks back toward now", field.string == "short one",
                          "draft=\(field.string.debugDescription)")
                    log.check("caret follows a SHORTER recalled prompt",
                          field.selectedRange().location == (field.string as NSString).length,
                          "caret=\(field.selectedRange().location) of \((field.string as NSString).length)")
                    arrow(false, into: panel)
                case 7:
                    log.check("↓ past the newest restores the empty composer", field.string.isEmpty,
                          "draft=\(field.string.debugDescription)")
                    type("x", into: panel)
                case 8:
                    log.check("typing still lands", field.string == "x", "draft=\(field.string.debugDescription)")
                    arrow(true, into: panel)
                case 9:
                    // The law that keeps ↑ usable at all: recall may only START
                    // from an empty composer, or a half-typed draft is eaten and
                    // a multi-line one becomes uneditable.
                    log.check("↑ in a draft does not recall", field.string == "x",
                          "draft=\(field.string.debugDescription)")
                    cleanup()
                    log.finish()
                default:
                    fail("harness ran past its steps")
                }
            }
        }
        app.run()
    }
}

// Composer keeps focus when messages appear: types into the empty panel, sends,
// then types again — through real key events, so a lost first responder shows up
// as "the keystroke went nowhere" exactly as it does for the user. `/nope` is an
// unknown slash command: it drives the real send path (rows appended, panel grows
// 120→440) without touching the network.
if CommandLine.arguments.contains("--smoke-input") {
    MainActor.assumeIsolated {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("hipshot-input-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        ConversationStore.overrideDirectory = scratch
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let providerStore = ProviderStore()
        let controller = PanelController(providerStore: providerStore, shortcutStore: ShortcutStore())
        controller.show()

        // Unbundled, this binary gets its own UserDefaults domain, so the provider
        // list is freshly generated and the app's stored key (keyed by the app's
        // provider UUID) doesn't match. --live borrows HIPSHOT_API_KEY like the
        // other live harnesses; the entry is removed again on the way out.
        // SecretStore writes the REAL secrets file (it has no scratch override),
        // so put back exactly what was there — deleting unconditionally would
        // destroy a key this debug profile already had.
        var borrowedAccount: String?
        var displacedSecret: String?
        if CommandLine.arguments.contains("--live"),
           let key = ProcessInfo.processInfo.environment["HIPSHOT_API_KEY"], !key.isEmpty,
           let provider = providerStore.selectedProvider {
            borrowedAccount = provider.id.uuidString
            displacedSecret = SecretStore.get(account: provider.id.uuidString)
            SecretStore.set(key, account: provider.id.uuidString)
        }
        func cleanup() {
            if let borrowedAccount {
                if let displacedSecret {
                    SecretStore.set(displacedSecret, account: borrowedAccount)
                } else {
                    SecretStore.delete(account: borrowedAccount)
                }
            }
            try? FileManager.default.removeItem(at: scratch)
        }

        func fail(_ message: String) -> Never {
            print("FAIL: \(message)")
            cleanup()
            exit(1)
        }
        @MainActor func type(_ character: String, into panel: NSWindow) {
            if !sendKey(character, to: panel) { fail("could not synthesize a keystroke") }
        }

        var step = 0
        weak var focusedBefore: NSTextView?
        var lastReplyID: UUID?
        var markedString = ""
        var composing = false
        var committedCJK = 0
        var lastTargetLength = 0
        var ticksSinceArrival = 0
        Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let panel = app.windows.first(where: { $0 is FloatingPanel }) else { fail("no panel") }
                step += 1
                switch step {
                case 1: return // settle
                case 2:
                    guard let field = composerTextView(in: panel.contentView) else { fail("no composer field") }
                    panel.makeFirstResponder(field)
                    focusedBefore = field
                    type("a", into: panel)
                case 3:
                    guard let field = composerTextView(in: panel.contentView) else { fail("composer vanished") }
                    if field.string != "a" { fail("baseline typing did not reach the composer (draft=\(field.string.debugDescription))") }
                    controller.chatStore.send("/nope") // rows appear, panel grows
                case 4...5:
                    return // let the growth animation and layout settle
                case 6:
                    guard let field = composerTextView(in: panel.contentView) else { fail("composer vanished after send") }
                    let same = field === focusedBefore
                    let isFirst = panel.firstResponder === field
                    print("after send: sameTextView=\(same) firstResponder=\(isFirst) rows=\(controller.chatStore.messages.count)")
                    type("b", into: panel)
                    // Assert on the keystroke, not on first responder: what matters
                    // is whether the user's next character lands.
                    if field.string != "ab" {
                        fail("typing after a new message went nowhere (draft=\(field.string.debugDescription), "
                             + "sameTextView=\(same), firstResponder=\(isFirst))")
                    }
                    print("static rows: ok")
                    // Phase 2: an IME composition (Chinese/Japanese/Korean pinyin
                    // etc.) is MARKED text — uncommitted, owned by the input
                    // context, and destroyed by any write to textView.string. A
                    // committed keystroke survives a transcript update; marked text
                    // is the thing that doesn't, so it needs its own check.
                    field.setMarkedText(
                        "ni", selectedRange: NSRange(location: 2, length: 0),
                        replacementRange: NSRange(location: NSNotFound, length: 0)
                    )
                    if !field.hasMarkedText() { fail("could not start a marked-text composition") }
                    markedString = field.string
                    controller.chatStore.send("/nope again") // rows appear → transcript re-renders
                case 7:
                    guard let field = composerTextView(in: panel.contentView) else { fail("composer vanished mid-composition") }
                    if !field.hasMarkedText() {
                        fail("IME composition was cancelled by a transcript update — "
                             + "marked text lost (was \(markedString.debugDescription), now \(field.string.debugDescription))")
                    }
                    // And it must still be composable: extend, then commit.
                    field.setMarkedText(
                        "niha", selectedRange: NSRange(location: 4, length: 0),
                        replacementRange: NSRange(location: NSNotFound, length: 0)
                    )
                    field.insertText("你好", replacementRange: field.markedRange())
                    if !field.string.contains("你好") {
                        fail("committing the composition did not reach the composer (draft=\(field.string.debugDescription))")
                    }
                    print("IME composition survived a transcript update and committed: \(field.string.debugDescription)")
                    // Phase 3 (--live, needs a configured provider): the same checks
                    // WHILE a reply streams and the typewriter re-renders the
                    // transcript ~30×/s. That is the state the user reported.
                    guard CommandLine.arguments.contains("--live") else {
                        print("PASS (offline; pass --live to also test during streaming)")
                        cleanup()
                        exit(0)
                    }
                    field.string = ""
                    controller.chatStore.send("Write about 250 words on the history of the fountain pen.")
                default:
                    guard CommandLine.arguments.contains("--live") else { fail("harness ran past its steps") }
                    guard let field = composerTextView(in: panel.contentView) else { fail("composer vanished mid-stream") }
                    // Wait for the reply to start, then type one character per tick.
                    let reply = controller.chatStore.messages.last(where: { $0.role == .assistant })?.text ?? ""
                    if reply.isEmpty {
                        if step > 60 {
                            let rows = controller.chatStore.messages
                                .map { "\($0.role.rawValue): \($0.text.prefix(120))" }
                                .joined(separator: "\n  ")
                            fail("no reply after 20s. Rows:\n  \(rows)")
                        }
                        return
                    }
                    if composing {
                        // The composition has now lived across a tick of streaming
                        // re-renders — the exact thing that used to abort it.
                        if !field.hasMarkedText() {
                            fail("IME composition was cancelled by the streaming transcript "
                                 + "(draft=\(field.string.debugDescription), replyChars=\(reply.count))")
                        }
                        field.insertText("好", replacementRange: field.markedRange())
                        composing = false
                        if !field.string.hasSuffix("好") {
                            fail("committing a mid-stream composition failed (draft=\(field.string.debugDescription))")
                        }
                        committedCJK += 1
                    } else {
                        let before = field.string
                        type("x", into: panel)
                        if field.string != before + "x" {
                            fail("keystroke lost while the reply was streaming "
                                 + "(draft=\(field.string.debugDescription), expected \((before + "x").debugDescription), "
                                 + "firstResponder=\(panel.firstResponder === field), replyChars=\(reply.count))")
                        }
                        field.setMarkedText(
                            "hao", selectedRange: NSRange(location: 3, length: 0),
                            replacementRange: NSRange(location: NSNotFound, length: 0)
                        )
                        composing = true
                    }
                    // `streamTarget` stops growing the moment the LAST chunk lands —
                    // the network turn is over there, whatever the typewriter is
                    // still doing. Ticks since that point measure how long the
                    // composer stayed locked afterwards.
                    let target = controller.chatStore.streamTargetLength
                    if target > lastTargetLength {
                        lastTargetLength = target
                        ticksSinceArrival = 0
                    } else if target > 0 {
                        ticksSinceArrival += 1
                    }
                    if !controller.chatStore.isStreaming, !composing, committedCJK >= 2 {
                        print("during a \(reply.count)-char reply: \(field.string.count) chars in the draft, "
                              + "\(committedCJK) IME compositions survived and committed")
                        // isStreaming must drop when the NETWORK turn ends, not when
                        // the typewriter finishes revealing: while it is true the send
                        // button is a Stop button and Return is a no-op, so a lagging
                        // reveal locked the composer for seconds after the reply had
                        // arrived. Being mid-reveal here is the point of the check.
                        let revealed = controller.chatStore.messages.last(where: { $0.role == .assistant })?.text.count ?? 0
                        let lockedFor = Double(ticksSinceArrival) * 0.4
                        print(String(format: "composer released %.1fs after the last chunk, with %d/%d chars revealed",
                                     lockedFor, revealed, target))
                        if lockedFor > 1.2 {
                            fail(String(format: "composer stayed locked %.1fs after the reply arrived — "
                                        + "isStreaming is tracking the typewriter, not the network", lockedFor))
                        }
                        // Forking mid-reveal: fork() persists the PARENT and then
                        // re-points the store at the branch, so a partial row here
                        // would be frozen into the parent's file and never
                        // corrected — the reply truncated for good.
                        if let replyID = controller.chatStore.messages.last(where: { $0.role == .assistant })?.id {
                            let parentID = controller.chatStore.conversationID
                            controller.chatStore.fork(at: replyID)
                            let onDisk = ConversationStore.loadResolved(id: parentID)?.messages
                                .last(where: { $0.role == .assistant })?.text.count ?? 0
                            print("forked mid-reveal: parent holds \(onDisk)/\(target) chars on disk")
                            if onDisk != target {
                                fail("forking mid-reveal persisted a truncated reply (\(onDisk)/\(target) chars)")
                            }
                        }
                        let userRows = controller.chatStore.messages.filter { $0.role == .user }.count
                        controller.chatStore.send("second turn")
                        if controller.chatStore.messages.filter({ $0.role == .user }).count != userRows + 1 {
                            fail("could not start a new turn while the reply was still revealing")
                        }
                        let tail = controller.chatStore.messages.first(where: { $0.id == lastReplyID })?.text.count ?? 0
                        if tail != target {
                            fail("sending mid-reveal left the previous reply truncated (\(tail)/\(target) chars)")
                        }
                        print("PASS")
                        cleanup()
                        exit(0)
                    }
                    lastReplyID = controller.chatStore.messages.last(where: { $0.role == .assistant })?.id
                }
            }
        }
        app.run()
    }
}

// ⌘Y history popover: asserts the shortcut opens it, that the filter field takes
// focus, and that ↓/↩ select and open a chat (the popover tears down).
if CommandLine.arguments.contains("--smoke-history") {
    MainActor.assumeIsolated {
        let scratch = installFindConversation()
        for title in ["alpha chat", "beta chat"] {
            ConversationStore.save(Conversation(
                id: UUID(), title: title, updatedAt: Date(),
                messages: [ChatMessage(role: .user, text: title)]
            ))
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let providerStore = ProviderStore()
        let shortcutStore = ShortcutStore()
        let controller = PanelController(providerStore: providerStore, shortcutStore: shortcutStore)
        controller.show()

        func filterField() -> NSTextField? {
            var found: NSTextField?
            func walk(_ view: NSView) {
                if let field = view as? NSTextField, field.placeholderString == "Search chats…" { found = field }
                for sub in view.subviews where found == nil { walk(sub) }
            }
            // Visible windows only: a dismissed popover keeps its window (and
            // view tree) around, so an unfiltered walk still finds the field.
            for window in app.windows where found == nil && window.isVisible {
                walk(window.contentView ?? NSView())
            }
            return found
        }

        func fail(_ message: String) -> Never {
            print("FAIL: \(message)")
            try? FileManager.default.removeItem(at: scratch)
            exit(1)
        }

        var step = 0
        Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let panel = app.windows.first(where: { $0 is FloatingPanel }) else { return }
                step += 1
                switch step {
                case 1...2:
                    return
                case 3:
                    guard let event = NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                        windowNumber: panel.windowNumber, context: nil,
                        characters: "y", charactersIgnoringModifiers: "y", isARepeat: false, keyCode: 16
                    ) else { fail("could not synthesize ⌘Y") }
                    if !panel.performKeyEquivalent(with: event) { fail("⌘Y was not handled by the panel") }
                case 4...5:
                    guard let field = filterField() else {
                        if step == 5 { fail("history popover did not appear on ⌘Y") }
                        return // popover animates in; give it one more tick
                    }
                    guard let editor = field.currentEditor(), field.window?.firstResponder === editor else {
                        fail("history filter field did not take first responder")
                    }
                    editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
                    editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                    step = 6
                case 6...7:
                    if filterField() != nil {
                        if step == 7 { fail("↩ did not open the selected chat / dismiss the popover") }
                        return
                    }
                    print("PASS")
                    try? FileManager.default.removeItem(at: scratch)
                    exit(0)
                default:
                    fail("harness ran past its steps")
                }
            }
        }
        app.run()
    }
}

// ⌘F find-in-chat: drives the real panel through open → type → step → close and
// asserts the find field takes focus, that stepping matches moves the transcript
// scroller, and that ⎋ tears the bar down again.
if CommandLine.arguments.contains("--smoke-find") {
    MainActor.assumeIsolated {
        let scratch = installFindConversation()
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let providerStore = ProviderStore()
        let shortcutStore = ShortcutStore()
        let controller = PanelController(providerStore: providerStore, shortcutStore: shortcutStore)
        controller.show()

        func findField(in root: NSView?) -> NSTextField? {
            var found: NSTextField?
            func walk(_ view: NSView) {
                if let field = view as? NSTextField, field.placeholderString == "Find in chat" { found = field }
                for sub in view.subviews where found == nil { walk(sub) }
            }
            if let root { walk(root) }
            return found
        }

        func fail(_ message: String) -> Never {
            print("FAIL: \(message)")
            try? FileManager.default.removeItem(at: scratch)
            exit(1)
        }

        /// Every painted highlight in the transcript, as (field, rect in field
        /// coordinates). Laid out independently of the app's own reveal code so
        /// the check isn't just the implementation agreeing with itself.
        func highlights(in root: NSView?) -> [(field: NSTextField, rect: NSRect, active: Bool)] {
            var result: [(NSTextField, NSRect, Bool)] = []
            func walk(_ view: NSView) {
                if let field = view as? NSTextField, field.isSelectable {
                    let attributed = field.attributedStringValue
                    attributed.enumerateAttribute(
                        .backgroundColor,
                        in: NSRange(location: 0, length: attributed.length)
                    ) { value, range, _ in
                        guard let color = value as? NSColor else { return }
                        let storage = NSTextStorage(attributedString: attributed)
                        let manager = NSLayoutManager()
                        let container = NSTextContainer(size: NSSize(
                            width: field.bounds.width, height: .greatestFiniteMagnitude
                        ))
                        container.lineFragmentPadding = 0
                        manager.addTextContainer(container)
                        storage.addLayoutManager(manager)
                        manager.ensureLayout(for: container)
                        let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                        let bounds = manager.boundingRect(forGlyphRange: glyphs, in: container)
                        let top = field.isFlipped ? bounds.minY : field.bounds.height - bounds.maxY
                        result.append((
                            field,
                            NSRect(x: bounds.minX, y: top, width: bounds.width, height: bounds.height),
                            color.alphaComponent > 0.3
                        ))
                    }
                }
                for sub in view.subviews { walk(sub) }
            }
            if let root { walk(root) }
            return result
        }

        func typeQuery(_ query: String) {
            guard let editor = findField(in: NSApp.windows.first(where: { $0 is FloatingPanel })?.contentView)?
                .currentEditor() else { fail("find field vanished") }
            editor.selectAll(nil)
            editor.insertText(query)
        }

        var step = 0
        var offsetAtFirstMatch: CGFloat = 0
        var measurementsBeforeTyping = 0
        Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let panel = app.windows.first(where: { $0 is FloatingPanel }) else { return }
                let scroll = transcriptScrollView(in: panel.contentView)
                step += 1
                switch step {
                case 1...2:
                    return // let the panel settle
                case 3:
                    guard let event = NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                        windowNumber: panel.windowNumber, context: nil,
                        characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3
                    ) else { fail("could not synthesize ⌘F") }
                    if !panel.performKeyEquivalent(with: event) { fail("⌘F was not handled by the panel") }
                case 4:
                    guard let field = findField(in: panel.contentView) else { fail("find bar did not appear on ⌘F") }
                    guard let editor = field.currentEditor(), panel.firstResponder === editor else {
                        fail("find field did not take first responder")
                    }
                    measurementsBeforeTyping = SelectableText.measurementCount
                    editor.insertText("needle")
                case 5:
                    guard let scroll else { fail("no transcript scroll view") }
                    // Highlights must be painted in place, and exactly one of
                    // them is the active hit.
                    let painted = highlights(in: panel.contentView)
                    let active = painted.filter(\.active)
                    print("painted highlights=\(painted.count) active=\(active.count)")
                    // 4: messages 1, 4 and 7 carry "needleN", plus "tailneedle".
                    if painted.count != 4 { fail("expected 4 painted matches, got \(painted.count)") }
                    if active.count != 1 { fail("expected exactly 1 active match, got \(active.count)") }
                    offsetAtFirstMatch = scroll.contentView.bounds.origin.y
                    guard let editor = findField(in: panel.contentView)?.currentEditor() else {
                        fail("find field vanished mid-search")
                    }
                    // doCommand routes through the field editor's delegate — the
                    // same path a real ↓ keypress takes.
                    editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
                case 6:
                    guard let scroll else { fail("no transcript scroll view") }
                    let moved = abs(scroll.contentView.bounds.origin.y - offsetAtFirstMatch)
                    print(String(format: "match 1 at offset %.0f, ↓ moved %.0f pt", offsetAtFirstMatch, moved))
                    if moved < 20 { fail("stepping to the next match did not scroll the transcript") }
                    // The exactness check: this needle sits at the END of a
                    // multi-page message.
                    typeQuery("tailneedle")
                case 7:
                    guard let scroll, let document = scroll.documentView else { fail("no transcript scroll view") }
                    let painted = highlights(in: panel.contentView)
                    guard painted.count == 1, let hit = painted.first else {
                        fail("expected 1 match for the tail needle, got \(painted.count)")
                    }
                    let inDocument = hit.field.convert(hit.rect, to: document)
                    let visible = scroll.documentVisibleRect
                    print(String(format: "tail hit y=%.0f (h=%.0f) visible %.0f…%.0f",
                                 inDocument.midY, hit.field.frame.height, visible.minY, visible.maxY))
                    if !visible.insetBy(dx: 0, dy: -1).intersects(inDocument) {
                        fail("the matched characters are off screen — scrolled to the message, not the hit")
                    }
                    let typed = SelectableText.measurementCount - measurementsBeforeTyping
                    print("transcript measurements during find typing=\(typed)")
                    if typed > 8 { fail("highlighting re-measured the transcript (\(typed) measurements)") }
                    guard let editor = findField(in: panel.contentView)?.currentEditor() else {
                        fail("find field vanished before ⎋")
                    }
                    editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
                case 8:
                    if findField(in: panel.contentView) != nil { fail("⎋ did not close the find bar") }
                    if !panel.isVisible { fail("⎋ closed the panel instead of the find bar") }
                    // Same IME rule as the composer, other widget: searching in
                    // Chinese means composing in this field while the transcript
                    // may re-render underneath it.
                    guard let event = NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                        windowNumber: panel.windowNumber, context: nil,
                        characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3
                    ) else { fail("could not synthesize ⌘F") }
                    _ = panel.performKeyEquivalent(with: event)
                case 9:
                    guard let editor = findField(in: panel.contentView)?.currentEditor() as? NSTextView else {
                        fail("find field did not reopen")
                    }
                    editor.setMarkedText(
                        "zhong", selectedRange: NSRange(location: 5, length: 0),
                        replacementRange: NSRange(location: NSNotFound, length: 0)
                    )
                    if !editor.hasMarkedText() { fail("could not start a composition in the find field") }
                    controller.chatStore.send("/nope") // rows appear → the whole panel re-renders
                case 10:
                    guard let editor = findField(in: panel.contentView)?.currentEditor() as? NSTextView else {
                        fail("find field vanished mid-composition")
                    }
                    if !editor.hasMarkedText() {
                        fail("IME composition in the find field was cancelled by a transcript update "
                             + "(now \(editor.string.debugDescription))")
                    }
                    print("find-field IME composition survived a transcript update")
                    print("PASS")
                    try? FileManager.default.removeItem(at: scratch)
                    exit(0)
                default:
                    fail("harness ran past its steps")
                }
            }
        }
        app.run()
    }
}

// Accent-color laws (no GUI, no network): .build/debug/HipShot --smoke-accent
//
// The custom accent turns any hex into HSB and back on every popover open, so
// that round trip has to be lossless; and the reason the picker is hand-rolled
// at all is that a color leaving 0…1 packs into #FFFFFF (the system color
// panel's extended-range colors did exactly that — "my accent turns white").
if CommandLine.arguments.contains("--smoke-accent") {
    func fail(_ message: String) -> Never {
        print("FAIL: \(message)")
        exit(1)
    }

    // 1. HSB → hex → HSB is stable at 8-bit precision.
    var checked = 0
    for hueStep in 0...20 {
        for saturation in [0.15, 0.5, 0.85, 1.0] {
            for brightness in [0.2, 0.6, 1.0] {
                let hue = Double(hueStep) / 20
                let first = Theme.hex(hue: hue, saturation: saturation, brightness: brightness)
                let (h, s, b) = Theme.hsb(first)
                let second = Theme.hex(hue: h, saturation: s, brightness: b)
                guard first == second else {
                    fail("hsb round trip drifted: \(first) → \(second) (h\(hue) s\(saturation) b\(brightness))")
                }
                guard first.count == 7, first.hasPrefix("#"), UInt64(first.dropFirst(), radix: 16) != nil else {
                    fail("emitted malformed hex \(first)")
                }
                checked += 1
            }
        }
    }

    // 2. Out-of-range input clamps instead of overflowing the hex. This is the
    //    white bug in miniature: 1.4 × 255 = 357 formatted as %02X is "165",
    //    which shifts every channel and reads back as a different color.
    //    Hue is an angle and WRAPS (1.4 → 0.4); saturation and brightness clamp.
    let clamped = Theme.hex(hue: 1.4, saturation: 2, brightness: 3)
    guard clamped == Theme.hex(hue: 0.4, saturation: 1, brightness: 1) else {
        fail("out-of-range HSB did not wrap hue / clamp saturation+brightness: \(clamped)")
    }
    for (hue, saturation, brightness) in [(1.4, 2.0, 3.0), (-0.3, -1.0, -2.0), (7.5, 0.5, 9.0)] {
        let hex = Theme.hex(hue: hue, saturation: saturation, brightness: brightness)
        guard hex.count == 7, UInt64(hex.dropFirst(), radix: 16) != nil else {
            fail("out-of-range HSB emitted malformed hex \(hex)")
        }
    }

    // 3. A malformed stored value falls back to the default accent, not black.
    let fallback = Theme.components(Theme.defaultAccentHex)
    for bad in ["", "#12", "#GGGGGG", "0A84FF00", "not a color"] {
        let parsed = Theme.components(bad)
        guard parsed == fallback else { fail("bad hex \(bad.isEmpty ? "<empty>" : bad) did not fall back to the default accent") }
    }
    guard Theme.components("#0a84ff") == Theme.components("#0A84FF") else { fail("hex parsing is case-sensitive") }

    // 4. Filled bubbles pick the more legible of black/white. Pale accents are
    //    exactly what fixed white text got wrong; mid-tone blues and purples are
    //    what a pure max-WCAG-ratio rule gets wrong in the other direction.
    let expectations: [(String, NSColor)] = [
        ("#FFFFFF", .black), ("#FFD60A", .black), ("#30D158", .black),
        ("#FF9F0A", .black), ("#9BE8F0", .black),
        ("#000000", .white), ("#0A84FF", .white), ("#BF5AF2", .white),
        ("#FF3B30", .white), ("#5A2AA0", .white),
    ]
    for (hex, expected) in expectations {
        let picked = Theme.contrastingNSColor(on: hex)
        guard picked == expected else {
            fail("\(hex) picked \(picked == NSColor.white ? "white" : "black") text")
        }
    }
    // The decision must be monotonic in lightness — one flip along a ramp, white
    // below and black above. An oscillating rule would strobe while dragging the
    // Brightness slider.
    for hue in [0.0, 0.25, 0.6, 0.85] {
        let decisions = (0...20).map { step -> Bool in
            let hex = Theme.hex(hue: hue, saturation: 0.7, brightness: Double(step) / 20)
            return Theme.contrastingNSColor(on: hex) == NSColor.black
        }
        // Brightness 0 is black, so every ramp starts on white text; saturated
        // reds and blues stay there even at full brightness (they are still
        // perceptually dark), so the flip to black is allowed, not required.
        guard decisions.first == false else { fail("hue \(hue): a black fill must take white text") }
        let flips = zip(decisions, decisions.dropFirst()).filter { $0 != $1 }.count
        guard flips <= 1 else { fail("hue \(hue): text color flipped \(flips) times along a brightness ramp") }
    }
    guard Theme.bubbleForegroundNSColor(style: .accentTint, accentHex: "#FFD60A") == .labelColor else {
        fail("tinted bubbles must keep label color — the fill is mostly panel")
    }

    // 5. Bubble-style migration: "quietGray" is gone, and decodes to the default.
    guard BubbleStyle(rawValue: "quietGray") == nil else { fail("quietGray is still a case") }
    guard BubbleStyle(rawValue: "quietGray") ?? .accentTint == .accentTint else { fail("quietGray must fall back to accentTint") }

    print("OK: \(checked) HSB round trips, clamping, hex fallbacks, contrast and bubble-style migration")
    exit(0)
}

// Attachment-capability laws (no GUI, no network, no defaults touched):
//   .build/debug/HipShot --smoke-attach-caps
//
// The 2026-07-23 capability design in miniature: resolution priority (manual
// exception > learned > authoritative metadata > kind default), images always
// sent, PDFs passed through as files exactly when the resolved answer says so,
// rejection attribution from STRUCTURED error fields only, manual exceptions
// sticking over learned ones, and OpenRouter modality decoding.
if CommandLine.arguments.contains("--smoke-attach-caps") {
    func fail(_ message: String) -> Never {
        print("FAIL: \(message)")
        exit(1)
    }

    // 1. Resolution chain: each field independently walks exception > metadata >
    //    default — an exception about images must not erase file metadata.
    let chain = ProviderStore.resolveCapabilities(
        exception: CapabilityException(images: false, files: nil, source: .learned),
        metadata: ModelCapabilities(images: true, files: true),
        kindDefault: AttachmentCapabilities(images: nil, files: false)
    )
    guard chain.images == false else { fail("exception must beat metadata for its own field") }
    guard chain.files == true else { fail("an images exception erased file metadata") }
    let bare = ProviderStore.resolveCapabilities(
        exception: nil, metadata: nil,
        kindDefault: AttachmentCapabilities(images: nil, files: false)
    )
    guard bare.images == nil, bare.files == false else { fail("kind default must answer when nothing else does") }

    // 2. Kind defaults: OpenAI preset fully capable (its API has no metadata to
    //    ask); custom endpoints optimistic on images and toggle-gated on files;
    //    the Codex route vision-only.
    let openAI = Provider(id: UUID(), name: "OpenAI", baseURL: "https://api.openai.com/v1", isPreset: true, defaultModel: "gpt-4o")
    guard ProviderStore.kindDefaultCapabilities(for: openAI, pdfPassThrough: false) == AttachmentCapabilities(images: true, files: true) else {
        fail("OpenAI preset must default to images+files")
    }
    let custom = Provider(id: UUID(), name: "Custom", baseURL: "https://example.com/v1", isPreset: false, defaultModel: "")
    guard ProviderStore.kindDefaultCapabilities(for: custom, pdfPassThrough: false) == AttachmentCapabilities(images: nil, files: false),
          ProviderStore.kindDefaultCapabilities(for: custom, pdfPassThrough: true) == AttachmentCapabilities(images: nil, files: true) else {
        fail("custom endpoints must be images-unknown and files-per-toggle")
    }
    let codex = Provider(id: UUID(), name: "sub", baseURL: "", isPreset: true, defaultModel: "", kind: .codexAppServer)
    guard ProviderStore.kindDefaultCapabilities(for: codex, pdfPassThrough: true) == AttachmentCapabilities(images: true, files: false) else {
        fail("the Codex route must be vision-only regardless of any toggle")
    }

    // 3. wireContent: a PDF becomes a native file part exactly when files ==
    //    true, its extracted text otherwise — and images are ALWAYS sent, even
    //    to a model recorded as refusing them (the warning lives in the
    //    composer; silently dropping them is the one forbidden outcome).
    let pdfMessage = ChatMessage(
        role: .user, text: "read this",
        attachments: [Attachment(
            filename: "doc.pdf",
            content: .pdf(dataURL: "data:application/pdf;base64,QUJD", extractedText: "extracted words"),
            note: nil
        )]
    )
    let asFile = ChatStore.wireContent(for: pdfMessage, capabilities: AttachmentCapabilities(images: nil, files: true))
    guard case .parts(let fileParts) = asFile,
          let filePart = fileParts.first(where: { $0.type == "file" }),
          filePart.file?.filename == "doc.pdf",
          filePart.file?.fileData == "data:application/pdf;base64,QUJD" else {
        fail("files==true must send the original PDF as a file part")
    }
    if case .parts(let parts) = asFile, parts.contains(where: { $0.text?.contains("extracted words") == true }) {
        fail("pass-through must not ALSO inline the extraction")
    }
    let asText = ChatStore.wireContent(for: pdfMessage, capabilities: AttachmentCapabilities(images: nil, files: false))
    guard case .text(let inlined) = asText, inlined.contains("extracted words"), inlined.contains("doc.pdf") else {
        fail("files==false must inline the extracted text")
    }
    let scanned = ChatMessage(
        role: .user, text: "",
        attachments: [Attachment(
            filename: "scan.pdf",
            content: .pdf(dataURL: "data:application/pdf;base64,QUJD", extractedText: ""),
            note: nil
        )]
    )
    guard case .text(let absence) = ChatStore.wireContent(for: scanned, capabilities: AttachmentCapabilities(images: nil, files: false)),
          absence.contains("could not be included") else {
        fail("a textless PDF on a text-only path must state its absence, not send an empty block")
    }
    let imageMessage = ChatMessage(
        role: .user, text: "look",
        attachments: [Attachment(filename: "shot.png", content: .image(dataURL: "data:image/jpeg;base64,QUJD"), note: nil)]
    )
    guard case .parts(let imageParts) = ChatStore.wireContent(for: imageMessage, capabilities: AttachmentCapabilities(images: false, files: false)),
          imageParts.contains(where: { $0.type == "image_url" }) else {
        fail("images must be sent even when the model is recorded as refusing them")
    }

    // 4. Attribution: structured fields only. A param path naming the exact part
    //    index resolves against what WE sent there; prose alone learns nothing;
    //    and nothing is ever attributed to a kind the request didn't carry.
    let sentHistory: [OpenAIChatClient.WireMessage] = [
        .init(role: "system", content: .text("prompt")),
        .init(role: "user", content: .parts([
            .imageDataURL("data:image/jpeg;base64,QUJD"),
            .fileDataURL(filename: "doc.pdf", dataURL: "data:application/pdf;base64,QUJD"),
            .text("hello"),
        ])),
    ]
    let paramBody = #"{"error":{"message":"whatever prose","type":"invalid_request_error","param":"messages.[1].content.[0].type","code":null}}"#
    guard OpenAIChatClient.attributeContentRejection(statusCode: 400, errorBody: paramBody, messages: sentHistory) == .images else {
        fail("a param naming the image part's index must attribute to images")
    }
    let fileParamBody = #"{"error":{"message":"x","param":"messages[1].content[1]","code":null}}"#
    guard OpenAIChatClient.attributeContentRejection(statusCode: 400, errorBody: fileParamBody, messages: sentHistory) == .files else {
        fail("a param naming the file part's index must attribute to files")
    }
    let proseBody = #"{"error":{"message":"this model does not support image input","param":null,"code":"invalid_request_error"}}"#
    guard OpenAIChatClient.attributeContentRejection(statusCode: 400, errorBody: proseBody, messages: sentHistory) == nil else {
        fail("prose-only errors must not be attributed — message text is never matched")
    }
    let textOnly: [OpenAIChatClient.WireMessage] = [.init(role: "user", content: .text("hi"))]
    guard OpenAIChatClient.attributeContentRejection(statusCode: 400, errorBody: paramBody, messages: textOnly) == nil else {
        fail("a request without typed parts can never be attributed")
    }
    guard OpenAIChatClient.attributeContentRejection(statusCode: 500, errorBody: paramBody, messages: sentHistory) == nil else {
        fail("server faults are not capability answers")
    }

    // 5. Exceptions merge per field, and manual is sticky: a later learned
    //    record updates fields but never demotes the source back to learned.
    let learned = ProviderStore.mergedException(nil, capability: .images, supported: false, source: .learned)
    guard learned.images == false, learned.files == nil, learned.source == .learned else { fail("learned record malformed") }
    let manual = ProviderStore.mergedException(learned, capability: .files, supported: false, source: .manual)
    guard manual.images == false, manual.files == false, manual.source == .manual else { fail("manual must merge onto learned") }
    let after = ProviderStore.mergedException(manual, capability: .images, supported: false, source: .learned)
    guard after.source == .manual else { fail("a learned record must not demote a manual exception") }

    // 6. OpenRouter modality decoding: capabilities exactly for entries that
    //    state them — absence stays absence.
    let fixture = #"{"data":[{"id":"vendor/vision-file","architecture":{"input_modalities":["text","image","file"]}},{"id":"vendor/text-only","architecture":{"input_modalities":["text"]}},{"id":"vendor/unstated"}]}"#
    guard let (ids, capabilities) = try? ProviderStore.decodeModelList(Data(fixture.utf8)) else {
        fail("model-list fixture failed to decode")
    }
    guard ids == ["vendor/text-only", "vendor/unstated", "vendor/vision-file"] else { fail("ids wrong: \(ids)") }
    guard capabilities["vendor/vision-file"] == ModelCapabilities(images: true, files: true),
          capabilities["vendor/text-only"] == ModelCapabilities(images: false, files: false),
          capabilities["vendor/unstated"] == nil else {
        fail("modality decoding wrong: \(capabilities)")
    }

    print("OK: resolution chain, kind defaults, wire forms, structured attribution, sticky manual exceptions, modality decoding")
    exit(0)
}

// Drop-target laws (no GUI, no network): .build/debug/HipShot --smoke-drop
//
// "Drag a fresh screenshot in" is a FILE-PROMISE drag: the PNG doesn't exist
// on disk until the destination receives the promise, so the old URL-only
// `.dropDestination(for: URL.self)` ignored it — that was the bug. In-process
// promise RESOLUTION cannot be simulated (the pasteboard server never calls a
// source back inside its own process — verified while writing this), so the
// promise law checks acceptance and that the receive was initiated; a live
// screenshot-thumbnail drag is the end-to-end check.
if CommandLine.arguments.contains("--smoke-drop") {
    MainActor.assumeIsolated {
        func fail(_ message: String) -> Never {
            print("FAIL: \(message)")
            exit(1)
        }
        func pump(timeout: TimeInterval, until check: () -> Bool, what: String) {
            let deadline = Date().addingTimeInterval(timeout)
            while !check() {
                guard Date() < deadline else { fail("timed out waiting for \(what)") }
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
            }
        }
        final class PromiseSource: NSObject, NSFilePromiseProviderDelegate {
            func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
                "Screenshot Smoke.png"
            }
            func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
                // Never reached in-process; the law only needs the promise on
                // the pasteboard to be well-formed.
                completionHandler(NSError(domain: "smoke-drop", code: 1))
            }
        }
        func scratchPasteboard(_ suffix: String) -> NSPasteboard {
            let pasteboard = NSPasteboard(name: .init("hipshot-smoke-drop-\(suffix)-\(ProcessInfo.processInfo.processIdentifier)"))
            pasteboard.clearContents()
            return pasteboard
        }

        let view = PanelDropView()
        let model = ComposerModel()
        view.onFileURLs = { model.handleFiles($0) }
        view.onImage = { model.handleImage($0, suggestedName: "dropped-image.jpg") }
        view.onError = { model.attachNotice = $0 }

        // 1. Registration: refuse any of these types and the drag never even
        //    highlights the panel. The promise list is the screenshot thumbnail.
        let registered = Set(view.registeredDraggedTypes.map(\.rawValue))
        for type in NSFilePromiseReceiver.readableDraggedTypes where !registered.contains(type) {
            fail("not registered for promise type \(type) — a screenshot-thumbnail drag would be refused")
        }
        for type in [NSPasteboard.PasteboardType.fileURL, .png, .tiff] where !registered.contains(type.rawValue) {
            fail("not registered for \(type.rawValue)")
        }

        // 2. A promise-only drag (the screenshot thumbnail) is accepted and
        //    initiates a receive; nothing attaches synchronously.
        let promiseSource = PromiseSource()
        let promisePasteboard = scratchPasteboard("promise")
        guard promisePasteboard.writeObjects([NSFilePromiseProvider(fileType: "public.png", delegate: promiseSource)]) else {
            fail("couldn't write a file promise to the scratch pasteboard")
        }
        guard view.accepts(promisePasteboard) else { fail("a file-promise drag is not accepted") }
        guard view.handleDrop(from: promisePasteboard) else { fail("a file-promise drop was not handled") }
        guard model.pendingAttachments.isEmpty else { fail("a promise drop attached synchronously — it must wait for the promised file") }
        guard let promiseDestination = view.lastPromiseDestination,
              FileManager.default.fileExists(atPath: promiseDestination.path) else {
            fail("a promise drop did not initiate a receive into a destination directory")
        }

        // 3. A plain file-URL drag still attaches end-to-end.
        let textURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("hipshot-smoke-drop-\(ProcessInfo.processInfo.processIdentifier).txt")
        do { try "drop smoke".write(to: textURL, atomically: true, encoding: .utf8) } catch {
            fail("couldn't write scratch file: \(error.localizedDescription)")
        }
        defer { try? FileManager.default.removeItem(at: textURL) }
        let filePasteboard = scratchPasteboard("file")
        guard filePasteboard.writeObjects([textURL as NSURL]) else { fail("couldn't write the file URL") }
        guard view.accepts(filePasteboard), view.handleDrop(from: filePasteboard) else { fail("a file-URL drop was not handled") }
        pump(timeout: 5, until: { !model.pendingAttachments.isEmpty }, what: "the file-URL attachment")
        guard case .text(let text) = model.pendingAttachments[0].content, text.contains("drop smoke") else {
            fail("the file-URL drop did not attach the file's text")
        }

        // 4. Raw image data with no file behind it (browser image drags; also
        //    the screenshot path on pasteboards that carry bitmap data).
        model.clear()
        let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            NSColor.systemRed.setFill()
            rect.fill()
            return true
        }
        let imagePasteboard = scratchPasteboard("image")
        guard imagePasteboard.writeObjects([image]) else { fail("couldn't write the image") }
        guard view.accepts(imagePasteboard), view.handleDrop(from: imagePasteboard) else { fail("a raw-image drop was not handled") }
        guard model.pendingAttachments.count == 1, case .image = model.pendingAttachments[0].content else {
            fail("the raw-image drop did not attach an image")
        }

        // 5. Priority: file URLs beat promises (no pointless copy through the
        //    temp dir) and beat image data (a Finder drag can carry the file
        //    icon as an image — matching images first would attach the icon).
        model.clear()
        let mixedPasteboard = scratchPasteboard("mixed")
        guard mixedPasteboard.writeObjects([
            textURL as NSURL,
            NSFilePromiseProvider(fileType: "public.png", delegate: promiseSource),
            image,
        ]) else { fail("couldn't write the mixed drag") }
        guard view.handleDrop(from: mixedPasteboard) else { fail("the mixed drop was not handled") }
        pump(timeout: 5, until: { !model.pendingAttachments.isEmpty }, what: "the mixed-drop attachment")
        guard model.pendingAttachments.count == 1, case .text = model.pendingAttachments[0].content else {
            fail("a drag carrying a file URL must attach the file, not the image data")
        }
        guard view.lastPromiseDestination == promiseDestination else {
            fail("a drag carrying a file URL must not also receive its file promise")
        }

        // 6. A text-only drag is someone dragging selected text — not ours.
        let stringPasteboard = scratchPasteboard("string")
        stringPasteboard.setString("just text", forType: .string)
        guard !view.accepts(stringPasteboard) else { fail("a text-only drag must not be accepted") }
        guard !view.handleDrop(from: stringPasteboard) else { fail("a text-only drop must not be handled") }

        print("OK: promise accepted + receive initiated, file URL and raw image attach, URL-first priority, text refused")
        exit(0)
    }
}

// Attach-notice guard: builds the REAL empty panel and drops unsupported
// .pptx files through the real PanelDropView path, so the failure notice
// renders exactly as a user sees it. The law: a notice is never
// height-compressed — the empty panel's height FOLLOWS measured content, so a
// Text that yields to the still-short window truncates (or paints past the
// card) and the height report never learns the missing lines. Discriminator:
// a long notice must settle TALLER than a short one; under the bug both
// truncate to the same single line and the delta collapses to zero.
// `--smoke-notice [png-path]` (optional PNG for eyeballing). A GUI harness —
// run it alone, like the other panel harnesses.
if let noticeIndex = CommandLine.arguments.firstIndex(of: "--smoke-notice") {
    MainActor.assumeIsolated {
        var pngPath: String?
        if CommandLine.arguments.count > noticeIndex + 1,
           !CommandLine.arguments[noticeIndex + 1].hasPrefix("--") {
            pngPath = CommandLine.arguments[noticeIndex + 1]
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.appearance = NSAppearance(named: .darkAqua)

        // Narrow width so the notice wraps; solid panel so the offscreen bitmap
        // is readable (glass has no backdrop to composite there).
        let defaults = UserDefaults.standard
        let priorWidth = defaults.object(forKey: "panelWidth")
        let priorGlass = defaults.object(forKey: "liquidGlass")
        defaults.set(520, forKey: "panelWidth")
        defaults.set(false, forKey: "liquidGlass")

        let controller = PanelController(providerStore: ProviderStore(), shortcutStore: ShortcutStore())
        controller.chatStore.newChat()
        controller.show()

        // Width is read once at panel init — safe to put back now. liquidGlass is
        // live @AppStorage: restoring it early would flip the panel back to glass
        // mid-run, so it goes back on the way out.
        if let priorWidth { defaults.set(priorWidth, forKey: "panelWidth") } else { defaults.removeObject(forKey: "panelWidth") }
        @MainActor func finish(_ code: Int32) -> Never {
            if let priorGlass { defaults.set(priorGlass, forKey: "liquidGlass") } else { defaults.removeObject(forKey: "liquidGlass") }
            exit(code)
        }

        @MainActor func findDropView(_ view: NSView?) -> PanelDropView? {
            guard let view else { return nil }
            if let drop = view as? PanelDropView { return drop }
            for sub in view.subviews { if let found = findDropView(sub) { return found } }
            return nil
        }

        // The refusal keys on NUL bytes (loadPlainText), not the extension —
        // a zip-style header with zeros is what makes the fake decks "binary".
        let names = ["SkVM_ 7-11.pptx",
                     "A quarterly all-hands deck with a truly unreasonable filename 2026-07 final v3.pptx"]
        let files = names.map { FileManager.default.temporaryDirectory.appendingPathComponent($0) }
        for file in files {
            try? Data([0x50, 0x4B, 0x03, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]).write(to: file)
        }
        @MainActor func cleanUpFiles() {
            for file in files { try? FileManager.default.removeItem(at: file) }
        }

        @MainActor func drop(_ file: URL) {
            guard let panel = app.windows.first(where: { $0 is FloatingPanel }),
                  let view = findDropView(panel.contentView) else {
                print("FAIL: no panel or drop view"); cleanUpFiles(); finish(1)
            }
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("hipshot-smoke-notice"))
            pasteboard.clearContents()
            pasteboard.writeObjects([file as NSURL])
            guard view.handleDrop(from: pasteboard) else {
                print("FAIL: drop not handled"); cleanUpFiles(); finish(1)
            }
        }
        @MainActor func settledHeight() -> CGFloat {
            guard let panel = app.windows.first(where: { $0 is FloatingPanel }) else {
                print("FAIL: no panel"); cleanUpFiles(); finish(1)
            }
            return panel.contentRect(forFrameRect: panel.frame).height
        }

        var shortHeight: CGFloat = 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            MainActor.assumeIsolated { drop(files[0]) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            MainActor.assumeIsolated {
                shortHeight = settledHeight()
                drop(files[1])
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) {
            MainActor.assumeIsolated {
                let longHeight = settledHeight()
                if let pngPath,
                   let panel = app.windows.first(where: { $0 is FloatingPanel }),
                   let view = panel.contentView,
                   let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    if let data = rep.representation(using: .png, properties: [:]) {
                        try? data.write(to: URL(fileURLWithPath: pngPath))
                        print("wrote \(pngPath)")
                    }
                }
                cleanUpFiles()
                print("short-notice contentH=\(Int(shortHeight)) long-notice contentH=\(Int(longHeight))")
                // One extra wrapped line is ~14pt; a compressed notice collapses
                // the delta to ~0 because both truncate to the same height.
                guard longHeight - shortHeight >= 10 else {
                    print("FAIL: a longer notice must grow the panel — it is being truncated")
                    finish(1)
                }
                print("PASS")
                finish(0)
            }
        }
        app.run()
    }
}

// Design QA: renders a view to PNG in-process (`--shot <settings|switcher> <path>`),
// so the layout can be checked without screen-recording permission.
if let shotIndex = CommandLine.arguments.firstIndex(of: "--shot"),
   CommandLine.arguments.count > shotIndex + 2 {
    MainActor.assumeIsolated {
        let which = CommandLine.arguments[shotIndex + 1]
        let path = CommandLine.arguments[shotIndex + 2]
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if CommandLine.arguments.contains("--dark") {
            app.appearance = NSAppearance(named: .darkAqua)
        } else if CommandLine.arguments.contains("--light") {
            app.appearance = NSAppearance(named: .aqua)
        }

        let defaults = UserDefaults.standard
        let providerKeys = [
            "providersJSON", "selectedProviderID", "knownModelsJSON", "selectedModelsJSON",
            "knownModelEffortsJSON", "defaultModelEffortsJSON", "selectedModelEffortsJSON",
            "accentColor", "customAccentColor", "bubbleStyle", "liquidGlass",
        ]
        let snapshot = providerKeys.reduce(into: [String: Any?]()) { $0[$1] = defaults.object(forKey: $1) }
        func restore() {
            for key in providerKeys {
                if let value = snapshot[key] ?? nil { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        // A custom accent already chosen, so the row renders its selected state
        // (`--no-custom` renders the untouched state instead).
        if which == "general", !CommandLine.arguments.contains("--no-custom") {
            // `--accent <hex>` overrides, for checking a fill's text color.
            var accent = "#E0655B"
            if let index = CommandLine.arguments.firstIndex(of: "--accent"),
               CommandLine.arguments.count > index + 1 {
                accent = CommandLine.arguments[index + 1]
            }
            defaults.set(accent, forKey: "accentColor")
            defaults.set(accent, forKey: "customAccentColor")
            if CommandLine.arguments.contains("--fill") {
                defaults.set(BubbleStyle.accentFill.rawValue, forKey: "bubbleStyle")
            }
        }

        let store = ProviderStore()
        let deepseek = Provider(id: UUID(), name: "DeepSeek", baseURL: "https://api.deepseek.com", isPreset: true, defaultModel: "deepseek-chat")
        let codex = ProviderStore.codexAppServerPreset()
        let codexModels = ["gpt-6-luna", "gpt-5.6-luna"]
        let codexEfforts = ["low", "medium", "high", "xhigh", "max"]
        let router = Provider(id: UUID(), name: "OpenRouter", baseURL: "https://openrouter.ai/api/v1", isPreset: true, defaultModel: "openrouter/auto")
        let ollama = Provider(id: UUID(), name: "Ollama (local)", baseURL: "http://localhost:11434/v1", isPreset: true, defaultModel: "")
        // Template-born (freeTemplate) so the settings shot exercises the Free
        // badge and the get-a-key band notice.
        let groq = Provider(id: UUID(), name: "Groq", baseURL: "https://api.groq.com/openai/v1", isPreset: false, defaultModel: "llama-3.3-70b", freeTemplate: "Groq")
        store.providers = [codex, deepseek, groq, router, ollama]
        store.knownModels = [
            codex.id: codexModels,
            deepseek.id: ["deepseek-chat", "deepseek-coder", "deepseek-reasoner"],
            groq.id: ["llama-3.3-70b", "mixtral-8x7b"],
        ]
        store.knownModelEfforts = [codex.id: Dictionary(uniqueKeysWithValues: codexModels.map { ($0, codexEfforts) })]
        store.defaultModelEfforts = [codex.id: Dictionary(uniqueKeysWithValues: codexModels.map { ($0, "medium") })]
        store.selectedModels = [
            codex.id: codexModels[0],
            deepseek.id: "deepseek-chat",
            groq.id: "llama-3.3-70b",
        ]
        store.selectedID = which == "switcher-effort" ? codex.id : deepseek.id

        let content: NSView
        let size: NSSize
        switch which {
        case "switcher", "switcher-effort":
            content = NSHostingView(rootView: ProviderSwitcher(store: store)
                .padding(20)
                .background(Color(nsColor: .windowBackgroundColor)))
            size = NSSize(width: which == "switcher-effort" ? 530 : 412, height: 340)
        case "general":
            content = NSHostingView(rootView: SettingsView(
                store: store, shortcutStore: ShortcutStore(),
                updates: UpdateChecker(), tab: .general
            ))
            size = NSSize(width: 540, height: 620)
        case "terminal":
            content = NSHostingView(rootView: SettingsView(
                store: store, shortcutStore: ShortcutStore(),
                updates: UpdateChecker(), tab: .terminal
            ))
            size = NSSize(width: 540, height: 620)
        case "thinking":
            // The waiting row mid-think, so the scrolling window and its expand
            // control can be eyeballed. Rendered directly — it is a plain view,
            // so this needs no production seam and no live provider.
            let thought = """
            **Considering the physics**

            Rayleigh scattering goes as 1/λ⁴, so shorter wavelengths scatter far more \
            than longer ones. That is why the daytime sky reads blue rather than violet — \
            the eye's sensitivity peaks away from violet, and some of it is absorbed high up.

            The answer should stay short: this is a quick-chat panel, not an optics lecture.
            """
            content = NSHostingView(rootView: VStack(alignment: .leading, spacing: 16) {
                WaitingIndicator(status: "Thinking…", reasoning: thought)
                Divider()
                // The expanded window, which the shot cannot click into.
                ThinkingScroller(text: thought, lines: WaitingIndicator.expandedLines)
                Divider()
                WaitingIndicator(status: "Starting Codex…")
            }
                .padding(20)
                .frame(width: 460, alignment: .leading)
                .background(Color(nsColor: .windowBackgroundColor)))
            size = NSSize(width: 460, height: 420)
        case "accent":
            content = NSHostingView(rootView: AccentPickerPopover(
                accentHex: .constant("#E0655B"), customHex: .constant("#E0655B")
            )
                .background(Color(nsColor: .windowBackgroundColor)))
            size = NSSize(width: 268, height: 190)
        case "transcript":
            // A finished turn with thinking attached, so the reasoning
            // disclosure and the last row's Retry / Edit prompt actions can be
            // eyeballed without driving a live provider. A scratch store keeps
            // the synthetic conversation out of the real history.
            //
            // Solid panel, like --smoke-notice: an offscreen bitmap has no
            // backdrop for glass to composite against, so the dark rendering
            // comes out as a white fog (the light one only looks fine by luck).
            defaults.set(false, forKey: "liquidGlass")
            let scratch = FileManager.default.temporaryDirectory
                .appendingPathComponent("hipshot-shot-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            ConversationStore.overrideDirectory = scratch
            // Seeded the supported way — saved to the scratch store, then
            // resumed by ChatStore.init like every other transcript harness.
            // That also makes the shot exercise `adopt`, the restore reveal and
            // the round-trip decode of `reasoning`, rather than bypassing them.
            ConversationStore.save(Conversation(
                id: UUID(), title: "Why is the sky blue?", updatedAt: Date(),
                messages: [
                    ChatMessage(role: .user, text: "Why is the sky blue?"),
                    ChatMessage(
                        role: .assistant,
                        text: "Shorter wavelengths scatter more in air, so blue light reaches your eyes from every direction.",
                        reasoning: "**Considering the physics**\n\nRayleigh scattering goes as 1/λ⁴, so blue scatters far more than red.\n\nThe answer should stay short — this is a quick-chat panel."
                    ),
                ]
            ))
            let chatStore = ChatStore(providerStore: store, shortcutStore: ShortcutStore())
            content = NSHostingView(rootView: ChatView(
                state: PanelState(), store: chatStore, providerStore: store,
                shortcutStore: ShortcutStore(), onClose: {}
            ))
            size = NSSize(width: 560, height: 420)
        default:
            content = NSHostingView(rootView: SettingsView(
                store: store, shortcutStore: ShortcutStore(),
                updates: UpdateChecker(), tab: .providers, editing: groq.id
            ))
            size = NSSize(width: 540, height: 620)
        }
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = content
        window.makeKeyAndOrderFront(nil)

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            MainActor.assumeIsolated {
                guard let view = window.contentView,
                      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                    print("FAIL: could not build a bitmap")
                    restore()
                    exit(1)
                }
                view.cacheDisplay(in: view.bounds, to: rep)
                guard let data = rep.representation(using: .png, properties: [:]) else {
                    print("FAIL: could not encode PNG")
                    restore()
                    exit(1)
                }
                try? data.write(to: URL(fileURLWithPath: path))
                print("wrote \(path)")
                restore()
                exit(0)
            }
        }
        app.run()
    }
}

// Delta 5's core rule, which is a BEHAVIOUR and not a look: browsing providers
// must never switch what the next message uses. Drives the real 7c switcher
// through provider → model → effort and asserts nothing commits until ↩, then asserts the
// catalog side (addCustom must not select) and that the green-dot predicate and
// the rail agree.
//
// Runs against the real ProviderStore — the provider defaults keys are
// snapshotted and restored on every exit path, and only `.test` base URLs are
// ever installed, so no network and no lasting change to the user's setup.
private actor CodexRefreshProbe {
    private(set) var calls = 0

    func inspect(includeModels: Bool) async throws -> CodexAppServerClient.Inspection {
        calls += 1
        try await Task.sleep(for: .milliseconds(150))
        return CodexAppServerClient.Inspection(
            email: "fake@example.test",
            plan: "test",
            models: includeModels ? ["fake-model"] : [],
            defaultModel: includeModels ? "fake-model" : nil,
            supportedEfforts: includeModels ? ["fake-model": ["low", "high"]] : [:],
            defaultEfforts: includeModels ? ["fake-model": "low"] : [:]
        )
    }
}

// Three simultaneous callers must share one inspection and publish one coherent
// result. This is intentionally independent of a real Codex installation.
if CommandLine.arguments.contains("--smoke-codex-refresh-coalescing") {
    Task { @MainActor in
        let defaults = UserDefaults.standard
        let keys = [
            "providersJSON", "selectedProviderID", "knownModelsJSON", "selectedModelsJSON",
            "knownModelEffortsJSON", "defaultModelEffortsJSON", "selectedModelEffortsJSON",
        ]
        let snapshot = keys.reduce(into: [String: Any?]()) { $0[$1] = defaults.object(forKey: $1) }
        func restore() {
            for key in keys {
                if let value = snapshot[key] ?? nil { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }

        let store = ProviderStore()
        let provider = ProviderStore.codexAppServerPreset()
        store.providers = [provider]
        store.selectedID = provider.id
        let probe = CodexRefreshProbe()
        async let first: Void = store.refreshCodexAppServer(
            includeModels: true,
            inspection: { try await probe.inspect(includeModels: $0) }
        )
        async let second: Void = store.refreshCodexAppServer(
            includeModels: true,
            inspection: { try await probe.inspect(includeModels: $0) }
        )
        async let third: Void = store.refreshCodexAppServer(
            includeModels: true,
            inspection: { try await probe.inspect(includeModels: $0) }
        )
        _ = await (first, second, third)

        let calls = await probe.calls
        let ready: Bool
        if case .ready = store.codexAppServerStatus { ready = true } else { ready = false }
        let passed = calls == 1
            && ready
            && store.knownModels[provider.id] == ["fake-model"]
            && !store.fetchingProviders.contains(provider.id)
        print("refresh-calls=\(calls) ready=\(ready) \(passed ? "PASS" : "FAIL")")
        restore()
        exit(passed ? 0 : 1)
    }
    RunLoop.main.run()
}

if CommandLine.arguments.contains("--smoke-providers") {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let defaults = UserDefaults.standard
        let providerKeys = [
            "providersJSON", "selectedProviderID", "knownModelsJSON", "selectedModelsJSON",
            "knownModelEffortsJSON", "defaultModelEffortsJSON", "selectedModelEffortsJSON",
        ]
        let snapshot = providerKeys.reduce(into: [String: Any?]()) { $0[$1] = defaults.object(forKey: $1) }
        func restore() {
            for key in providerKeys {
                if let value = snapshot[key] ?? nil {
                    defaults.set(value, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
            }
        }
        func fail(_ message: String) -> Never {
            print("FAIL: \(message)")
            restore()
            exit(1)
        }

        let store = ProviderStore()
        let alpha = Provider(id: UUID(), name: "Harness A", baseURL: "https://a.test/v1", isPreset: true, defaultModel: "a-1")
        let beta = Provider(id: UUID(), name: "Harness B", baseURL: "https://b.test/v1", isPreset: true, defaultModel: "b-1")
        store.providers = [alpha, beta]
        store.knownModels = [alpha.id: ["a-1", "a-2"], beta.id: ["b-1", "b-2"]]
        store.selectedModels = [alpha.id: "a-1", beta.id: "b-1"]
        store.knownModelEfforts = [
            beta.id: ["b-1": ["low", "medium", "high"], "b-2": ["low", "medium", "high"]],
        ]
        store.defaultModelEfforts = [beta.id: ["b-1": "medium", "b-2": "medium"]]
        store.selectedModelEfforts = [:]
        store.selectedID = alpha.id
        guard store.configuredProviders.map(\.id) == [alpha.id, beta.id] else {
            fail("seeded providers are not both offered by the switcher")
        }
        guard store.currentReasoningEffort == nil else {
            fail("provider without effort capabilities acquired an effort value")
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 490, height: 400),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.contentView = NSHostingView(rootView: ProviderSwitcher(store: store))
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)

        /// The switcher's invisible first responder (ProviderSwitcher.KeyCaptureView).
        func captureView() -> NSView? {
            // Match the AppKit view itself, not SwiftUI's representable host —
            // the host's class name embeds the wrapped type's name too.
            var found: NSView?
            func walk(_ view: NSView) {
                if String(describing: type(of: view)).contains("CaptureView"), view.acceptsFirstResponder {
                    found = view
                }
                for sub in view.subviews where found == nil { walk(sub) }
            }
            walk(window.contentView ?? NSView())
            return found
        }

        func send(_ keyCode: UInt16, _ label: String) {
            guard let view = captureView() else { fail("switcher key capture view vanished") }
            guard let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode
            ) else { fail("could not synthesize \(label)") }
            view.keyDown(with: event)
        }

        var step = 0
        Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { _ in
            MainActor.assumeIsolated {
                step += 1
                switch step {
                case 1:
                    return // let the popover body appear and claim first responder
                case 2:
                    guard let view = captureView() else { fail("switcher did not install its key capture view") }
                    guard window.firstResponder === view else {
                        fail("switcher key capture view did not take first responder")
                    }
                    send(125, "↓")             // rail: Harness A → Harness B
                    if store.selectedID != alpha.id {
                        fail("arrowing the provider rail COMMITTED — preview must not switch (delta 5, 7c)")
                    }
                case 3:
                    send(124, "→")             // into the model column
                    send(125, "↓")             // b-1 → b-2
                    if store.selectedID != alpha.id {
                        fail("moving into the model column committed a provider switch")
                    }
                    if store.currentModel != "a-1" {
                        fail("previewing another provider's models changed the live model")
                    }
                case 4:
                    send(124, "→")             // into the effort column (default medium)
                    send(125, "↓")             // medium → high
                    if store.selectedID != alpha.id || store.selectedModelEfforts[beta.id] != nil {
                        fail("previewing effort committed before ↩")
                    }
                case 5:
                    send(36, "↩")
                case 6:
                    if store.selectedID != beta.id { fail("↩ did not commit the previewed provider") }
                    if store.selectedModels[beta.id] != "b-2" { fail("↩ did not commit the focused model") }
                    if store.selectedModelEfforts[beta.id]?["b-2"] != "high" {
                        fail("↩ did not commit the focused effort")
                    }
                    if store.currentConfig()?.reasoningEffort != "high" {
                        fail("committed effort did not reach ProviderConfig")
                    }
                    print("preview stayed inert; ↩ committed Harness B · b-2 · high")

                    // Catalog side (7b): adding a provider in Settings must not
                    // redirect the live conversation.
                    let added = store.addCustom()
                    if store.selectedID != beta.id {
                        fail("addCustom() switched the live provider — Settings must never write selectedID")
                    }
                    store.remove(added)

                    // Free-tier templates (2026-08-04): same never-select law,
                    // unique names on re-add, the origin marker the Free badge
                    // and band notice key on, and sane URLs (chat/completions
                    // and models are appended, so no trailing slash).
                    guard let template = FreeProviderTemplate.all.first else {
                        fail("free template list is empty")
                    }
                    let firstAdd = store.addTemplate(template)
                    let secondAdd = store.addTemplate(template)
                    if store.selectedID != beta.id {
                        fail("addTemplate() switched the live provider — Settings must never write selectedID")
                    }
                    let templateRows = store.providers.filter { [firstAdd, secondAdd].contains($0.id) }
                    if Set(templateRows.map(\.name)).count != 2 {
                        fail("re-adding a template did not unique its name")
                    }
                    if templateRows.contains(where: { $0.freeTemplate != template.name || $0.isPreset }) {
                        fail("template rows must be custom providers carrying their free-tier origin")
                    }
                    for entry in FreeProviderTemplate.all {
                        guard let url = URL(string: entry.baseURL), url.scheme == "https",
                              !(url.host() ?? "").isEmpty, !entry.baseURL.hasSuffix("/") else {
                            fail("free template \(entry.name) has a malformed base URL: \(entry.baseURL)")
                        }
                        if URL(string: entry.keyURL)?.scheme != "https" {
                            fail("free template \(entry.name) has a malformed key URL: \(entry.keyURL)")
                        }
                    }
                    store.remove(firstAdd)
                    store.remove(secondAdd)
                    print("free templates: inert add, unique names, origin marker, sane URLs")

                    // The green dot and the rail are one predicate: every
                    // configured provider is offered, and the only row the rail
                    // adds is the live one.
                    let rail = Set(store.configuredProviders.map(\.id))
                    for provider in store.providers {
                        let configured = store.isConfigured(provider)
                        if configured && !rail.contains(provider.id) {
                            fail("\(provider.name) is green in Settings but missing from the switcher")
                        }
                        if !configured && rail.contains(provider.id) && provider.id != store.selectedID {
                            fail("\(provider.name) is offered by the switcher but gray in Settings")
                        }
                    }
                    print("green-dot law matches the switcher rail")
                    print("PASS")
                    restore()
                    exit(0)
                default:
                    fail("harness ran past its steps")
                }
            }
        }
        app.run()
    }
}

// An LSUIElement app that opens nothing on launch reads as broken, and
// double-clicking it again — the natural retry — used to be a literal no-op.
// This drives the REAL launch path with the install marker cleared:
//   .build/debug/HipShot --smoke-firstrun
// (a GUI harness: it takes key window, so don't run it beside the others.)
if CommandLine.arguments.contains("--smoke-firstrun") {
    let launchDelegate = MainActor.assumeIsolated { AppDelegate() }
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.delegate = launchDelegate
        app.setActivationPolicy(.accessory)

        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: AppDelegate.hasLaunchedKey)
        func restore() {
            if let saved { defaults.set(saved, forKey: AppDelegate.hasLaunchedKey) }
            else { defaults.removeObject(forKey: AppDelegate.hasLaunchedKey) }
        }
        // Pretend this machine has never run HipShot.
        defaults.removeObject(forKey: AppDelegate.hasLaunchedKey)

        var failures: [String] = []
        func check(_ passed: Bool, _ law: String) {
            print("\(passed ? "ok  " : "FAIL") \(law)")
            if !passed { failures.append(law) }
        }
        func step(_ delay: TimeInterval, _ body: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(body) }
        }

        // The launch UI is posted from applicationDidFinishLaunching via
        // main.async, and the hint waits a further 0.35s behind the panel.
        step(1.0) {
            check(launchDelegate.isPanelOnScreen, "first launch opens the panel")
            check(FirstRunHint.isShowing, "first launch points at the menu bar icon")
            check(defaults.bool(forKey: AppDelegate.hasLaunchedKey), "the install marker is recorded")
            check(!FirstRunHint.shortcutDescription.isEmpty, "the hint names a real recorded shortcut")

            FirstRunHint.dismiss()
            launchDelegate.hidePanel()
        }
        // Second launch on the same machine: silent, as it has always been.
        step(1.5) {
            launchDelegate.presentLaunchUI(loginItem: false)
        }
        step(2.0) {
            check(!launchDelegate.isPanelOnScreen, "a later launch stays out of the way")

            // ...and a login-item launch stays silent even on a fresh install:
            // the user asked for HipShot to be READY at boot, not to greet them.
            defaults.removeObject(forKey: AppDelegate.hasLaunchedKey)
            launchDelegate.presentLaunchUI(loginItem: true)
        }
        step(2.5) {
            check(!launchDelegate.isPanelOnScreen, "a login-item launch never opens the panel")

            // The headline fix: double-clicking an already-running app.
            _ = launchDelegate.applicationShouldHandleReopen(app, hasVisibleWindows: false)
        }
        step(3.0) {
            check(launchDelegate.isPanelOnScreen, "reopening the app shows the panel")
            restore()
            print(failures.isEmpty ? "PASS" : "FAIL: \(failures.joined(separator: "; "))")
            exit(failures.isEmpty ? 0 : 1)
        }
        app.run()
    }
}

/// A smoke test that hangs must fail fast, not run for minutes.
func smokeWatchdog(_ seconds: TimeInterval) {
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
        print("TIMEOUT: smoke test still running after \(Int(seconds)) s")
        exit(2)
    }
}

// Expand (⌘F): the panel grows with the notch's springs, in both styles, stays
// on screen, goes back to exactly its old frame, and never saves the big size
// as the user's. Needs a stored chat (an empty chat has nothing to expand).
if CommandLine.arguments.contains("--smoke-large") {
    let launchDelegate = MainActor.assumeIsolated { AppDelegate() }
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.delegate = launchDelegate
        app.setActivationPolicy(.accessory)
        smokeWatchdog(45)
        let defaults = UserDefaults.standard
        let keys = [AppDelegate.hasLaunchedKey, "panelPinned", PanelStyle.key, NewChatTimeout.key, "panelWidth", "panelExpandedHeight", "panelTopLeft", "panelExpanded"]
        let saved = keys.map { defaults.object(forKey: $0) }
        defaults.set(true, forKey: AppDelegate.hasLaunchedKey)
        defaults.set(NewChatTimeout.never.rawValue, forKey: NewChatTimeout.key) // keep the stored chat open
        defaults.set(false, forKey: "panelExpanded")
        launchDelegate.panelState.pinned = true
        func restore() {
            for (key, value) in zip(keys, saved) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        let controller = launchDelegate.smokePanelController
        guard let recent = controller.chatStore.recent.first else {
            print("skip: no stored chat to expand")
            restore(); exit(0)
        }
        var failures: [String] = []
        func check(_ ok: Bool, _ law: String) {
            print("\(ok ? "ok  " : "FAIL") \(law)")
            if !ok { failures.append(law) }
        }
        func step(_ delay: TimeInterval, _ body: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(body) }
        }
        var panel: NSWindow? { app.windows.first { $0 is FloatingPanel } }
        func open() { _ = launchDelegate.applicationShouldHandleReopen(app, hasVisibleWindows: false) }
        func near(_ a: NSRect, _ b: NSRect) -> Bool {
            abs(a.minX - b.minX) < 1.5 && abs(a.minY - b.minY) < 1.5 && abs(a.width - b.width) < 1.5 && abs(a.height - b.height) < 1.5
        }
        var before = NSRect.zero
        var samples: [CGFloat] = []
        func round(_ style: PanelStyle, startAt: TimeInterval, then next: @escaping @MainActor () -> Void) {
            step(startAt) {
                // A style change closes an open panel; let that settle first.
                defaults.set(style.rawValue, forKey: PanelStyle.key)
                launchDelegate.hidePanel()
            }
            step(startAt + 0.8) {
                open()
            }
            step(startAt + 1.3) {
                controller.chatStore.loadConversation(recent.id)
            }
            step(startAt + 2.6) {
                guard let panel else { check(false, "\(style): panel exists"); return }
                before = panel.frame
                check(controller.canToggleLarge, "\(style): a chat can be expanded")
                samples = []
                controller.toggleLarge()
                let timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { _ in
                    MainActor.assumeIsolated { if let p = panel as NSWindow? { samples.append(p.frame.height) } }
                }
                step(0.9) { timer.invalidate() }
            }
            step(startAt + 3.8) {
                guard let panel, let screen = panel.screen else { return }
                let big = panel.frame
                check(controller.isLarge, "\(style): expanded")
                check(big.width > before.width + 50 && big.height > before.height + 50, "\(style): bigger (\(Int(big.width))×\(Int(big.height)) from \(Int(before.width))×\(Int(before.height)))")
                check(big.width < screen.frame.width && big.height < screen.frame.height, "\(style): not the whole screen")
                check(screen.frame.insetBy(dx: -1, dy: -1).contains(big), "\(style): fully on screen")
                if style == .floating, let top = samples.max() { check(top > big.height + 1, "\(style): the spring overshoots (bounce)") }
                check(defaults.double(forKey: "panelWidth") != big.width, "\(style): the big size is not saved as the user's")
                controller.toggleLarge()
            }
            step(startAt + 5.0) {
                guard let panel else { return }
                check(!controller.isLarge, "\(style): back to normal")
                check(near(panel.frame, before), "\(style): same frame as before (\(panel.frame) vs \(before))")
                // The choice lasts: expand, close, reopen: still expanded.
                controller.toggleLarge()
            }
            step(startAt + 5.8) {
                launchDelegate.hidePanel()
            }
            step(startAt + 6.4) {
                open()
            }
            step(startAt + 7.2) {
                guard let panel else { return }
                check(controller.isLarge, "\(style): reopens expanded after being closed expanded")
                check(panel.frame.width > before.width + 50, "\(style): reopened frame is large (\(Int(panel.frame.width))×\(Int(panel.frame.height)))")
                // Turning it off lasts too.
                controller.toggleLarge()
            }
            step(startAt + 8.4) {
                launchDelegate.hidePanel()
            }
            step(startAt + 9.0) {
                open()
            }
            step(startAt + 9.8) {
                guard let panel else { return }
                check(!controller.isLarge, "\(style): reopens normal after being turned off")
                check(near(panel.frame, before), "\(style): reopened frame is the normal one")
                // New chat while expanded: shrink to the compact panel, then
                // grow back out when a chat has messages again.
                controller.toggleLarge()
            }
            step(startAt + 11.2) {
                controller.chatStore.newChat()
            }
            step(startAt + 12.4) {
                guard let panel else { return }
                check(panel.frame.width < before.width + 2, "\(style): new chat while expanded shrinks the width (\(Int(panel.frame.width)) vs normal \(Int(before.width)))")
                check(panel.frame.height < before.height, "\(style): and the height (\(Int(panel.frame.height)))")
                controller.chatStore.loadConversation(recent.id)
            }
            step(startAt + 13.6) {
                guard let panel else { return }
                check(controller.isLarge && panel.frame.width > before.width + 50, "\(style): the next chat grows back out (\(Int(panel.frame.width))×\(Int(panel.frame.height)))")
                controller.toggleLarge()
            }
            step(startAt + 14.8) {
                launchDelegate.hidePanel()
                next()
            }
        }
        round(.floating, startAt: 0.5) {
            round(.notch, startAt: 0.2) {
                restore()
                print(failures.isEmpty ? "PASS" : "FAIL: \(failures.joined(separator: "; "))")
                exit(failures.isEmpty ? 0 : 1)
            }
        }
        app.run()
    }
}

// Closing while the open animation is still playing must play the close from
// where the open had got to, not make the window vanish.
if CommandLine.arguments.contains("--smoke-quick-close") {
    let launchDelegate = MainActor.assumeIsolated { AppDelegate() }
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.delegate = launchDelegate
        app.setActivationPolicy(.accessory)
        smokeWatchdog(45)
        let defaults = UserDefaults.standard
        let keys = [AppDelegate.hasLaunchedKey, "panelPinned", PanelStyle.key, NewChatTimeout.key, "panelExpanded"]
        let saved = keys.map { defaults.object(forKey: $0) }
        defaults.set(true, forKey: AppDelegate.hasLaunchedKey)
        defaults.set(NewChatTimeout.never.rawValue, forKey: NewChatTimeout.key)
        defaults.set(false, forKey: "panelExpanded")
        launchDelegate.panelState.pinned = true
        func restore() {
            for (key, value) in zip(keys, saved) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        var failures: [String] = []
        func check(_ ok: Bool, _ law: String) {
            print("\(ok ? "ok  " : "FAIL") \(law)")
            if !ok { failures.append(law) }
        }
        func step(_ delay: TimeInterval, _ body: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(body) }
        }
        var panel: NSWindow? { app.windows.first { $0 is FloatingPanel } }
        func open() { _ = launchDelegate.applicationShouldHandleReopen(app, hasVisibleWindows: false) }
        let delays: [TimeInterval] = [0.03, 0.08, 0.15, 0.9]
        func run(_ style: PanelStyle, at start: TimeInterval, then next: @escaping @MainActor () -> Void) {
            step(start) {
                defaults.set(style.rawValue, forKey: PanelStyle.key)
                launchDelegate.hidePanel()
            }
            var t = start + 1.0
            for delay in delays {
                let at = t
                var closedAt: CFTimeInterval = 0
                var visibleFor: CFTimeInterval = 0
                var alphas: [CGFloat] = []
                step(at) { open() }
                step(at + delay) {
                    closedAt = CACurrentMediaTime()
                    alphas = [panel?.alphaValue ?? -1]
                    launchDelegate.hidePanel()
                    let timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 240, repeats: true) { timer in
                        MainActor.assumeIsolated {
                            if panel?.isVisible == true { alphas.append(panel?.alphaValue ?? -1) }
                            if panel?.isVisible != true {
                                visibleFor = CACurrentMediaTime() - closedAt
                                timer.invalidate()
                            }
                        }
                    }
                    RunLoop.main.add(timer, forMode: .common)
                }
                step(at + delay + 1.6) {
                    let jump = zip(alphas, alphas.dropFirst()).map { abs($0 - $1) }.max() ?? 0
                    let minimum: CFTimeInterval = style == .notch ? 0.1 : 0.08
                    check(visibleFor >= minimum, "\(style): closing \(Int(delay * 1000)) ms into the open plays the close animation (\(Int(visibleFor * 1000)) ms)")
                    if style == .floating {
                        check(jump < 0.5, "\(style): the fade is continuous (largest step \(String(format: "%.2f", jump)))")
                    }
                }
                t += delay + 2.0
            }
            step(t) { next() }
        }
        run(.floating, at: 0.5) {
            run(.notch, at: 0.5) {
                restore()
                print(failures.isEmpty ? "PASS" : "FAIL: \(failures.joined(separator: "; "))")
                exit(failures.isEmpty ? 0 : 1)
            }
        }
        app.run()
    }
}

// Separate sizes: chat and terminal each remember their own expanded choice, and
// switching modes grows or shrinks the panel to match. With the setting off, one
// choice covers both. Needs a stored chat (an empty chat has no expanded size).
if CommandLine.arguments.contains("--smoke-separate-sizes") {
    let launchDelegate = MainActor.assumeIsolated { AppDelegate() }
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.delegate = launchDelegate
        app.setActivationPolicy(.accessory)
        smokeWatchdog(45)
        let defaults = UserDefaults.standard
        let keys = [AppDelegate.hasLaunchedKey, "panelPinned", PanelStyle.key, NewChatTimeout.key, "terminalEnabled",
                    PanelController.expandedKey, PanelController.terminalExpandedKey, PanelController.separateSizesKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defaults.set(true, forKey: AppDelegate.hasLaunchedKey)
        defaults.set(NewChatTimeout.never.rawValue, forKey: NewChatTimeout.key)
        defaults.set(true, forKey: "terminalEnabled")
        launchDelegate.panelState.pinned = true
        func restore() {
            for (key, value) in zip(keys, saved) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        let controller = launchDelegate.smokePanelController
        let state = launchDelegate.panelState
        guard let recent = controller.chatStore.recent.first else {
            print("skip: no stored chat"); restore(); exit(0)
        }
        var failures: [String] = []
        func check(_ ok: Bool, _ law: String) {
            print("\(ok ? "ok  " : "FAIL") \(law)")
            if !ok { failures.append(law) }
        }
        func step(_ delay: TimeInterval, _ body: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(body) }
        }
        var panel: NSWindow? { app.windows.first { $0 is FloatingPanel } }
        func open() { _ = launchDelegate.applicationShouldHandleReopen(app, hasVisibleWindows: false) }
        /// Samples the window height from now for 1.1 s. A mode switch must go
        /// straight to the new size: a shrink never dips below where it ends, and a
        /// grow never goes past it by more than the spring's overshoot. (The bug:
        /// it first sprang to the OTHER mode's height, then moved again.)
        func watchHeight(_ label: String) {
            let startHeight = panel?.frame.height ?? 0
            var lo = startHeight, hi = startHeight
            let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard let h = panel?.frame.height else { return }
                    lo = min(lo, h); hi = max(hi, h)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            step(1.1) {
                timer.invalidate()
                let end = panel?.frame.height ?? 0
                if end < startHeight {
                    check(lo >= end - 3, "\(label): shrinks straight to \(Int(end)) (lowest point \(Int(lo)))")
                } else {
                    check(hi <= end + 14, "\(label): grows straight to \(Int(end)) (highest point \(Int(hi)))")
                }
            }
        }
        func big(_ f: NSRect, _ than: NSRect) -> Bool { f.width > than.width + 50 && f.height > than.height + 50 }
        func run(_ style: PanelStyle, at start: TimeInterval, then next: @escaping @MainActor () -> Void) {
            // Steps are chained: each waits its gap after the previous one ACTUALLY ran,
            // so a slow step (loading a big chat) cannot squeeze the waits after it.
            var queue: [(TimeInterval, @MainActor () -> Void)] = []
            var lastX = 0.0
            func at(_ x: Double, _ body: @escaping @MainActor () -> Void) { queue.append((x - lastX, body)); lastX = x }
            func play(_ index: Int = 0) {
                guard index < queue.count else { return }
                let (gap, body) = queue[index]
                step(gap) { body(); play(index + 1) }
            }
            var normal = NSRect.zero
            var large = NSRect.zero
            var terminalNormal = NSRect.zero
            at(0) {
                defaults.set(style.rawValue, forKey: PanelStyle.key)
                defaults.set(true, forKey: PanelController.separateSizesKey)
                defaults.set(false, forKey: PanelController.expandedKey)
                defaults.removeObject(forKey: PanelController.terminalExpandedKey)
                state.mode = .chat
                launchDelegate.hidePanel()
            }
            at(0.8) { open() }
            at(1.3) { controller.chatStore.loadConversation(recent.id) }
            at(2.6) {
                guard let panel else { return }
                normal = panel.frame
                controller.toggleLarge() // chat: expanded
            }
            at(4.0) {
                guard let panel else { return }
                large = panel.frame
                check(controller.isLarge && big(large, normal), "\(style): chat expanded (\(Int(large.width))×\(Int(large.height)))")
                state.mode = .terminal
            }
            at(5.4) {
                // The terminal has made no choice of its own yet: it follows the chat's.
                check(controller.isLarge, "\(style): terminal with no choice of its own follows the shared one")
                controller.toggleLarge() // terminal: normal
            }
            at(6.8) {
                guard let panel else { return }
                terminalNormal = panel.frame
                check(!controller.isLarge && !big(panel.frame, normal), "\(style): terminal shrunk on its own (\(Int(panel.frame.width))×\(Int(panel.frame.height)))")
                watchHeight("\(style) terminal → chat")
                state.mode = .chat
            }
            at(8.2) {
                guard let panel else { return }
                check(controller.isLarge && big(panel.frame, terminalNormal), "\(style): back to chat: the panel grows to chat's expanded size")
                watchHeight("\(style) chat → terminal")
                state.mode = .terminal
            }
            at(9.6) {
                guard let panel else { return }
                check(!controller.isLarge && !big(panel.frame, normal), "\(style): back to terminal: the panel shrinks to terminal's size")
                // Setting off: one choice (chat's, expanded) covers both.
                defaults.set(false, forKey: PanelController.separateSizesKey)
                state.mode = .chat
            }
            at(11.0) {
                check(controller.isLarge, "\(style): setting off, chat: expanded")
                state.mode = .terminal
            }
            at(12.4) {
                check(controller.isLarge, "\(style): setting off, terminal: expanded too (shared choice)")
                controller.toggleLarge() // shared choice: off
            }
            at(13.8) {
                state.mode = .chat
            }
            at(15.0) {
                check(!controller.isLarge, "\(style): setting off: turning it off in terminal turned it off for chat")
                launchDelegate.hidePanel()
                next()
            }
            play()
        }
        run(.floating, at: 0.5) {
            run(.notch, at: 0.5) {
                state.mode = .chat
                restore()
                print(failures.isEmpty ? "PASS" : "FAIL: \(failures.joined(separator: "; "))")
                exit(failures.isEmpty ? 0 : 1)
            }
        }
        app.run()
    }
}

// Chat <-> terminal toggled quickly on an empty chat: terminal mode must end at
// the full terminal size, however the toggles are timed against the resize.
// The coding-agent monitor, notch indicator and Agents page, entirely
// offscreen: no AppDelegate, no panel, no window is ever ordered on screen
// (this runs on a machine someone is using). Fake Claude Code and Codex logs
// in a temp folder; the indicator draws into a bare layer; the SwiftUI views
// render through ImageRenderer. PNGs land in $HIPSHOT_SMOKE_OUT (default: temp).
if CommandLine.arguments.contains("--smoke-agents-render") {
    let root = FileManager.default.temporaryDirectory.appending(path: "hipshot-agent-smoke-\(UUID().uuidString.prefix(6))")
    let claudeDir = root.appending(path: "claude/projects/-tmp-demo")
    let codexDir = root.appending(path: "codex/sessions/2026/12/22")
    for dir in [claudeDir, codexDir] { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    let sid = UUID().uuidString.lowercased()
    let claudeLog = claudeDir.appending(path: "\(sid).jsonl")
    let codexLog = codexDir.appending(path: "rollout-2026-12-22T00-00-00-\(UUID().uuidString).jsonl")
    AgentEngine.rootsOverride = "claude=\(root.appending(path: "claude/projects").path),codex=\(root.appending(path: "codex/sessions").path)"
    AgentEngine.limitsDisabled = true
    // Our own registry and process table, never the real ones.
    let sessionsDir = root.appending(path: "claude/sessions")
    try? FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
    AgentEngine.claudeSessionsDirOverride = sessionsDir
    AgentEngine.claudeIdleSettle = 1
    AgentProcesses.override = []
    func registry(_ status: String, at date: Date = Date()) {
        let entry: [String: Any] = ["pid": Int(getpid()), "sessionId": sid, "status": status,
                                    "statusUpdatedAt": Int(date.timeIntervalSince1970 * 1000)]
        try? JSONSerialization.data(withJSONObject: entry).write(to: sessionsDir.appending(path: "\(getpid()).json"))
    }
    registry("busy")
    let out = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HIPSHOT_SMOKE_OUT"] ?? NSTemporaryDirectory())
    func write(_ url: URL, _ lines: [[String: Any]]) {
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        handle.seekToEndOfFile()
        for line in lines {
            var data = try! JSONSerialization.data(withJSONObject: line)
            data.append(0x0A)
            handle.write(data)
        }
        try? handle.close()
    }
    func stamp(_ date: Date = Date()) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }
    var responses = 0
    func claudeRespond(final: Bool) {
        responses += 1
        write(claudeLog, [["type": "assistant", "isSidechain": false, "timestamp": stamp(), "sessionId": sid, "cwd": "/tmp/demo",
                           "requestId": "r\(responses)",
                           "message": ["id": "m\(responses)", "role": "assistant", "model": "claude-opus-5-5",
                                       "stop_reason": final ? "end_turn" : "tool_use",
                                       "usage": ["input_tokens": 3, "cache_creation_input_tokens": 1200,
                                                 "cache_read_input_tokens": 24000, "output_tokens": 400]]]])
    }
    func codexLine(_ type: String, _ payload: [String: Any]) {
        write(codexLog, [["timestamp": stamp(), "type": type, "payload": payload]])
    }
    let now = Date().timeIntervalSince1970
    // Earlier days, for the four-week squares: one finished response each.
    for (daysAgo, tokens) in [(1, 8000), (2, 30000), (4, 3000), (6, 60000), (9, 12000), (13, 45000), (20, 5000), (26, 20000)] {
        let day = Date().addingTimeInterval(-Double(daysAgo) * 86400)
        write(claudeLog, [["type": "assistant", "isSidechain": false, "timestamp": stamp(day), "sessionId": sid, "cwd": "/tmp/demo",
                           "requestId": "h\(daysAgo)",
                           "message": ["id": "hist\(daysAgo)", "role": "assistant", "model": "claude-opus-5-5", "stop_reason": "end_turn",
                                       "usage": ["input_tokens": 3, "cache_creation_input_tokens": tokens,
                                                 "cache_read_input_tokens": tokens * 4, "output_tokens": tokens / 10]]]])
    }
    // Earlier today: a finished Claude turn, so the page has history.
    write(claudeLog, [["type": "user", "isSidechain": false, "isMeta": false, "timestamp": stamp(Date().addingTimeInterval(-60)),
                       "sessionId": sid, "cwd": "/tmp/demo", "message": ["role": "user", "content": "go"]]])
    claudeRespond(final: false)

    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        smokeWatchdog(40)
        let defaults = UserDefaults.standard
        let keys = [AgentMonitor.enabledKey, AgentIndicator.enabledKey, AgentIndicatorReading.key]
        let saved = keys.map { defaults.object(forKey: $0) }
        defaults.set(true, forKey: AgentMonitor.enabledKey)
        defaults.set(true, forKey: AgentIndicator.enabledKey)
        defaults.set(AgentIndicatorReading.elapsed.rawValue, forKey: AgentIndicatorReading.key)
        func restore() {
            for (key, value) in zip(keys, saved) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
            try? FileManager.default.removeItem(at: root)
        }
        var failures: [String] = []
        func check(_ ok: Bool, _ law: String) {
            print("\(ok ? "ok  " : "FAIL") \(law)")
            if !ok { failures.append(law) }
        }
        func finish() {
            restore()
            print(failures.isEmpty ? "PASS" : "FAIL: \(failures.joined(separator: "; "))")
            exit(failures.isEmpty ? 0 : 1)
        }
        /// Polls the main run loop until `condition`, or gives up after `limit`.
        @MainActor func wait(_ limit: TimeInterval, until condition: @escaping @MainActor () -> Bool, then next: @escaping @MainActor (Bool) -> Void) {
            let deadline = Date().addingTimeInterval(limit)
            @MainActor func poll() {
                if condition() { return next(true) }
                if Date() > deadline { return next(false) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { MainActor.assumeIsolated(poll) }
            }
            poll()
        }
        @MainActor func render<V: View>(_ view: V, _ name: String, width: CGFloat, height: CGFloat) {
            let renderer = ImageRenderer(content: view
                .frame(width: width, height: height)
                .background(Color.black)
                .environment(\.islandStyle, true)
                .environment(\.colorScheme, .dark))
            renderer.scale = 2
            guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
                return check(false, "render \(name)")
            }
            try? png.write(to: out.appending(path: name))
        }
        /// For views ImageRenderer leaves blank (ScrollView, Charts): a hosting
        /// view that is never put in a window, drawn into a bitmap.
        @MainActor func renderHosted<V: View>(_ view: V, _ name: String, width: CGFloat, height: CGFloat, island: Bool = true, dark: Bool = true) {
            let host = NSHostingView(rootView: view
                .frame(width: width, height: height)
                .background(island ? Color.black : dark ? Color(white: 0.16) : Color(white: 0.93))
                .environment(\.islandStyle, island)
                .environment(\.colorScheme, dark ? .dark : .light))
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            host.layoutSubtreeIfNeeded()
            // Let SwiftUI settle (GeometryReader, the chart) before drawing.
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return check(false, "render \(name)") }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: out.appending(path: name))
        }
        let monitor = AgentMonitor.shared
        let notch = NotchAnchor(rect: CGRect(x: 640, y: 924, width: 185, height: 32), isPhysical: true)

        for kind in AgentKind.allCases {
            check(NSImage(systemSymbolName: kind.symbol, accessibilityDescription: nil) != nil, "\(kind.shortName)'s symbol \(kind.symbol) exists")
        }
        // Indicator laws that need no monitor.
        let indicator = NotchActivityIndicator(offscreen: true)
        indicator.update(anchor: notch, chat: false, live: [])
        check(!indicator.isShown, "nothing working: no indicator")
        indicator.update(anchor: notch, chat: true, live: [])
        check(indicator.isShown && indicator.wings == .init(left: 30, right: 0), "chat only: a 30pt left wing, no right wing (\(indicator.wings))")
        indicator.smokeRender(to: out.appending(path: "indicator-chat.png"))
        indicator.update(anchor: NotchAnchor(rect: notch.rect, isPhysical: false), chat: true, live: [])
        check(!indicator.isShown, "no physical notch: never drawn")

        monitor.smokeStart(kinds: [.claude, .codex])
        wait(10, until: { monitor.snapshot.live.contains { $0.kind == .claude } }) { ok in
            check(ok, "the monitor sees the live Claude turn")
            let one = monitor.snapshot.live
            indicator.update(anchor: notch, chat: false, live: one)
            let w = indicator.wings
            check(indicator.isShown && w.left == w.right && (44...80).contains(w.left), "one agent: equal wings within 44–80 (\(w.left), \(w.right))")
            indicator.smokeRender(to: out.appending(path: "indicator-claude.png"))

            // Codex starts a turn too.
            codexLine("session_meta", ["id": "codex-smoke", "cwd": "/tmp/other"])
            codexLine("turn_context", ["model": "gpt-6-sol", "cwd": "/tmp/other"])
            codexLine("event_msg", ["type": "task_started", "started_at": Int(now)])
            codexLine("token_usage_record", ["response_id": "resp1",
                      "usage": ["input_tokens": 9000, "cached_input_tokens": 8000, "cache_write_input_tokens": 0, "output_tokens": 220]])
            codexLine("event_msg", ["type": "token_count", "rate_limits": ["limit_id": "codex",
                      "primary": ["used_percent": 42.0, "window_minutes": 300, "resets_at": Int(now) + 3 * 3600],
                      "secondary": ["used_percent": 81.0, "window_minutes": 43200, "resets_at": Int(now) + 4 * 86400],
                      "plan_type": "plus"]])
            claudeRespond(final: false)
            wait(10, until: { Set(monitor.snapshot.live.map(\.kind)) == [.claude, .codex] }) { ok in
                let live = monitor.snapshot.live
                check(ok, "both turns live: \(live.map(\.kind.rawValue).sorted())")
                if let earliest = live.map(\.started).min() {
                    let reading = AgentIndicator.reading(live, mode: .elapsed, now: Date())
                    check(reading == AgentFormat.elapsed(Date().timeIntervalSince(earliest)), "the timer counts from the earliest turn (\(reading))")
                }
                indicator.update(anchor: notch, chat: false, live: live)
                let w = indicator.wings
                check(w.left == w.right && (44...80).contains(w.left), "two agents: equal wings within 44–80 (\(w.left))")
                indicator.smokeRender(to: out.appending(path: "indicator-two.png"))
                indicator.update(anchor: notch, chat: true, live: live)
                check(indicator.wings.left >= w.left, "chat dot + agents: the left wing makes room (\(indicator.wings.left))")
                indicator.smokeRender(to: out.appending(path: "indicator-chat-agents.png"))
                check(monitor.snapshot.limits[.codex] != nil, "Codex plan limits read from its log")

                // The SwiftUI side, offscreen.
                render(HStack(spacing: 0) {
                    NotchAgentGlyphs()
                    Color.clear.frame(width: 185)
                    NotchAgentReading()
                    Spacer()
                }.padding(.horizontal, 60), "band.png", width: 520, height: 32)
                renderHosted(AgentsModeView(period: .constant(.today)).padding(12), "page-today.png", width: 600, height: 760)
                renderHosted(AgentsModeView(period: .constant(.month)).padding(12), "page-month.png", width: 600, height: 760)
                renderHosted(AgentsModeView(period: .constant(.today)).padding(12), "page-narrow.png", width: 420, height: 900)
                renderHosted(AgentsModeView(period: .constant(.today)).padding(12), "page-window-dark.png", width: 600, height: 760, island: false)
                renderHosted(AgentsModeView(period: .constant(.today)).padding(12), "page-window-light.png", width: 600, height: 760, island: false, dark: false)

                // Both turns end.
                claudeRespond(final: true)
                codexLine("event_msg", ["type": "task_complete"])
                wait(10, until: { monitor.snapshot.live.isEmpty }) { ok in
                    check(ok, "the turns ended: nothing live")
                    indicator.update(anchor: notch, chat: false, live: monitor.snapshot.live)
                    check(!indicator.isShown, "the turns ended: the wings draw in")

                    // (a) /compact: the summary it writes is not a prompt.
                    registry("idle", at: Date().addingTimeInterval(-2))
                    func user(_ content: Any, _ extra: [String: Any] = [:]) {
                        var line: [String: Any] = ["type": "user", "isSidechain": false, "timestamp": stamp(),
                                                   "sessionId": sid, "cwd": "/tmp/demo",
                                                   "message": ["role": "user", "content": content]]
                        line.merge(extra) { $1 }
                        write(claudeLog, [line])
                    }
                    user("<command-name>/compact</command-name>")
                    user("This session is being continued from a previous conversation…", ["isCompactSummary": true, "isVisibleInTranscriptOnly": true])
                    user("<local-command-stdout>Compacted</local-command-stdout>")
                    user("<bash-input>ls</bash-input>")
                    wait(4, until: { !monitor.snapshot.live.isEmpty }) { appeared in
                        check(!appeared, "/compact and `!` commands never show as working")

                        // (b) Claude says idle before the last line lands.
                        registry("idle", at: Date().addingTimeInterval(-2))
                        user("one more thing")
                        claudeRespond(final: false)
                        wait(5, until: { !monitor.snapshot.live.isEmpty }) { _ in
                        wait(8, until: { monitor.snapshot.live.isEmpty }) { ok in
                            check(ok, "registry idle from before the last line: the turn still closes")

                            // (c) Codex killed mid-turn: no end, no Codex process.
                            AgentEngine.codexOrphanQuiet = 2
                            codexLine("event_msg", ["type": "task_started", "started_at": Int(Date().timeIntervalSince1970)])
                            wait(5, until: { monitor.snapshot.live.contains { $0.kind == .codex } }) { seen in
                                check(seen, "a new Codex turn shows as working")
                                wait(10, until: { monitor.snapshot.live.isEmpty }) { ok in
                                    check(ok, "Codex turn with no process left: closes after its quiet window \(monitor.snapshot.live.map { "\($0.kind)" })")
                                    finish()
                                }
                            }
                        }
                        }
                    }
                }
            }
        }
        app.run()
    }
}

if CommandLine.arguments.contains("--smoke-mode-toggle") {
    let launchDelegate = MainActor.assumeIsolated { AppDelegate() }
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.delegate = launchDelegate
        app.setActivationPolicy(.accessory)
        smokeWatchdog(90)
        let defaults = UserDefaults.standard
        let keys = [AppDelegate.hasLaunchedKey, "panelPinned", PanelStyle.key, NewChatTimeout.key, "terminalEnabled", "panelExpanded"]
        let saved = keys.map { defaults.object(forKey: $0) }
        defaults.set(true, forKey: AppDelegate.hasLaunchedKey)
        defaults.set(NewChatTimeout.never.rawValue, forKey: NewChatTimeout.key)
        defaults.set(true, forKey: "terminalEnabled")
        defaults.set(false, forKey: "panelExpanded")
        launchDelegate.panelState.pinned = true
        func restore() {
            for (key, value) in zip(keys, saved) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        let controller = launchDelegate.smokePanelController
        let state = launchDelegate.panelState
        var failures: [String] = []
        func check(_ ok: Bool, _ law: String) {
            print("\(ok ? "ok  " : "FAIL") \(law)")
            if !ok { failures.append(law) }
        }
        func step(_ delay: TimeInterval, _ body: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(body) }
        }
        var panel: NSWindow? { app.windows.first { $0 is FloatingPanel } }
        func open() { _ = launchDelegate.applicationShouldHandleReopen(app, hasVisibleWindows: false) }
        let delays: [TimeInterval] = [0.0, 0.03, 0.06, 0.1, 0.2, 0.5]
        func run(_ style: PanelStyle, expanded: Bool, at start: TimeInterval, then next: @escaping @MainActor () -> Void) {
            step(start) {
                defaults.set(expanded, forKey: "panelExpanded")
                defaults.set(style.rawValue, forKey: PanelStyle.key)
                launchDelegate.hidePanel()
            }
            step(start + 0.5) { open() }
            step(start + 0.9) { controller.chatStore.newChat() }
            var reference: CGFloat = 0
            step(start + 1.3) { state.mode = .terminal }
            step(start + 2.1) {
                reference = panel?.frame.height ?? 0
                print("     \(style) expanded=\(expanded) terminal height when settled: \(Int(reference))")
            }
            // Each iteration starts from settled terminal mode and ends in it:
            // chat (the shrink starts), terminal again `delay` later, then check.
            var t = start + 2.3
            for delay in delays {
                let at = t
                step(at) { state.mode = .chat }
                step(at + delay) { state.mode = .terminal }
                step(at + delay + 0.8) {
                    let h = panel?.frame.height ?? 0
                    check(abs(h - reference) < 3, "\(style)\(expanded ? " (expanded)" : ""): terminal after a toggle \(Int(delay * 1000)) ms into the shrink is full size (\(Int(h)) vs \(Int(reference)))")
                }
                t += delay + 0.9
            }
            step(t) { launchDelegate.hidePanel(); next() }
        }
        run(.floating, expanded: false, at: 0.5) {
            run(.notch, expanded: false, at: 0.5) {
                run(.floating, expanded: true, at: 0.5) {
                    run(.notch, expanded: true, at: 0.5) {
                        state.mode = .chat
                        restore()
                        print(failures.isEmpty ? "PASS" : "FAIL: \(failures.joined(separator: "; "))")
                        exit(failures.isEmpty ? 0 : 1)
                    }
                }
            }
        }
        app.run()
    }
}

// First-run defaults and the default key bindings: notch style, terminal mode on,
// ⇧⌘F find, ⌘[ / ⌘] previous / next tab, ⌘F expand. The key checks go through the
// real matcher with synthesized key events.
if CommandLine.arguments.contains("--smoke-defaults") {
    var failures = 0
    func check(_ name: String, _ ok: Bool) {
        print("\(ok ? "PASS" : "FAIL")  \(name)")
        if !ok { failures += 1 }
    }
    check("default panel style is notch", PanelStyle.defaultStyle == .notch)
    check("terminal mode is on by default", AppDefaults.terminalEnabledDefault)
    func event(_ keyCode: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                         context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: keyCode)
    }
    let cmd = NSEvent.ModifierFlags.command
    MainActor.assumeIsolated {
        let cases: [(String, UInt16, String, NSEvent.ModifierFlags, AppShortcut)] = [
            ("⌘F expands", 3, "f", cmd, .expand),
            ("⇧⌘F finds", 3, "F", [.command, .shift], .find),
            ("⌘[ previous tab", 33, "[", cmd, .previousTab),
            ("⌘] next tab", 30, "]", cmd, .nextTab),
        ]
        for (name, code, chars, flags, shortcut) in cases {
            guard let e = event(code, chars, flags) else { check(name, false); continue }
            // Only meaningful while the binding is the default (not customised on this Mac).
            if shortcut.current != shortcut.defaultShortcut { print("skip  \(name): customised on this Mac"); continue }
            check(name, shortcut.matches(e))
        }
        if let e = event(33, "[", cmd), AppShortcut.previousTab.current == AppShortcut.previousTab.defaultShortcut {
            check("panel routes ⌘[ to previous", FloatingPanel.shortcut(for: e) == .previous)
        }
        if let e = event(30, "]", cmd), AppShortcut.nextTab.current == AppShortcut.nextTab.defaultShortcut {
            check("panel routes ⌘] to next", FloatingPanel.shortcut(for: e) == .next)
        }
        if let e = event(3, "f", cmd), AppShortcut.expand.current == AppShortcut.expand.defaultShortcut {
            check("panel routes ⌘F to expand", FloatingPanel.shortcut(for: e) == .toggleLarge)
        }
        if let e = event(11, "B", [.command, .shift]), AppShortcut.toggleBlur.current == AppShortcut.toggleBlur.defaultShortcut {
            check("panel routes ⇧⌘B to the background blur", FloatingPanel.shortcut(for: e) == .toggleBlur)
        }
        if let e = event(3, "F", [.command, .shift]) {
            check("⇧⌘F is not taken by the panel (find handles it)", FloatingPanel.shortcut(for: e) == nil)
        }
        // No two defaults share a binding.
        let all = AppShortcut.allCases.map(\.defaultShortcut)
        check("no two default shortcuts collide", Set(all.map { "\($0)" }).count == all.count)
    }
    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
    exit(failures == 0 ? 0 : 1)
}

// New chat after inactivity: the preset table decides whether a panel that was
// closed for N seconds opens on a new chat. Pure logic, no app launch.
if CommandLine.arguments.contains("--smoke-idle-newchat") {
    var failures = 0
    func check(_ name: String, _ ok: Bool) {
        print("\(ok ? "PASS" : "FAIL")  \(name)")
        if !ok { failures += 1 }
    }
    check("every time resets at 0 s", NewChatTimeout.everyTime.isExpired(closedFor: 0))
    check("never never resets", !NewChatTimeout.never.isExpired(closedFor: 10_000_000))
    for option in NewChatTimeout.allCases where option.rawValue > 0 {
        let limit = Double(option.rawValue)
        check("\(option.label): no reset just under", !option.isExpired(closedFor: limit - 1))
        check("\(option.label): resets at the limit", option.isExpired(closedFor: limit))
    }
    check("9 presets", NewChatTimeout.allCases.count == 9)
    check("default is 5 minutes", NewChatTimeout.defaultValue == 300)
    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
    exit(failures == 0 ? 0 : 1)
}

// The panel lives in a private window-server Space (OverlaySpace). A night with the
// lid closed left that Space hidden, so the panel opened "visible" but drew nothing
// and HipShot looked dead until relaunched. This hides the Space the same way and
// checks that showing the panel heals it.
if CommandLine.arguments.contains("--smoke-overlay-hidden") {
    let launchDelegate = MainActor.assumeIsolated { AppDelegate() }
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.delegate = launchDelegate
        app.setActivationPolicy(.accessory)

        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: AppDelegate.hasLaunchedKey)
        defaults.set(true, forKey: AppDelegate.hasLaunchedKey) // no first-run greeting
        // Pinned: a smoke process is not the frontmost app, and the focus-loss
        // auto-hide would close the panel at random — this test is about the Space.
        let savedPin = defaults.object(forKey: "panelPinned")
        launchDelegate.panelState.pinned = true
        func restore() {
            if let saved { defaults.set(saved, forKey: AppDelegate.hasLaunchedKey) }
            else { defaults.removeObject(forKey: AppDelegate.hasLaunchedKey) }
            if let savedPin { defaults.set(savedPin, forKey: "panelPinned") }
            else { defaults.removeObject(forKey: "panelPinned") }
        }

        var failures: [String] = []
        @MainActor func check(_ passed: Bool, _ law: String) {
            print("\(passed ? "ok  " : "FAIL") \(law)  [\(describe())]")
            if !passed { failures.append(law) }
        }
        func step(_ delay: TimeInterval, _ body: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(body) }
        }
        func finish() {
            restore()
            print(failures.isEmpty ? "PASS" : "FAIL: \(failures.joined(separator: "; "))")
            exit(failures.isEmpty ? 0 : 1)
        }
        var panel: NSWindow? { app.windows.first { $0 is FloatingPanel } }
        func drawn() -> Bool { panel?.occlusionState.contains(.visible) ?? false }
        @MainActor func describe() -> String {
            guard let panel else { return "no panel" }
            return "visible=\(panel.isVisible) drawn=\(drawn()) alpha=\(panel.alphaValue) spaces=\(OverlaySpace.spaces(of: panel, mask: 0xF).sorted())"
        }

        guard let overlay = OverlaySpace.shared else {
            print("skip: OverlaySpace unavailable on this macOS (nothing to heal)")
            finish()
            return
        }
        func open() { _ = launchDelegate.applicationShouldHandleReopen(app, hasVisibleWindows: false) }
        step(0.5) { open() }
        step(1.5) {
            check(drawn(), "baseline: the panel draws normally")
            launchDelegate.hidePanel()
        }
        // Control, self-heal off: proves a hidden Space really is the broken state.
        step(2.0) {
            check(overlay.hideForTesting(), "the Space can be hidden (CGSHideSpaces resolved)")
            overlay.selfHealEnabled = false
            open()
        }
        step(3.0) {
            check(panel?.isVisible == true && !drawn(),
                  "control: with the Space hidden, a shown panel draws nothing")
            launchDelegate.hidePanel()
        }
        // The fix: same broken state, self-heal on.
        let spaceBefore = overlay.space
        step(3.5) {
            overlay.selfHealEnabled = true
            open()
        }
        step(5.0) {
            check(panel?.isVisible == true && drawn(),
                  "with the Space hidden, a shown panel is on screen (the fix)")
            print("     late heals needed: \(overlay.healCount), space \(spaceBefore) → \(overlay.space) (\(spaceBefore == overlay.space ? "refresh was enough" : "recovered into a new Space"))")
            launchDelegate.hidePanel()
        }
        // The wake path: refresh alone re-shows a hidden Space, before any show.
        step(5.5) {
            _ = overlay.hideForTesting()
            overlay.refresh(reason: "smoke")
            overlay.selfHealEnabled = false
            open()
        }
        step(6.5) {
            check(panel?.isVisible == true && drawn(),
                  "refresh (the wake handler) re-shows a hidden Space")
            // Last resort: the windows move to a new Space and the old one goes.
            let old = overlay.space
            check(overlay.recover() && overlay.space != old, "recover makes a new Space")
            if let panel { check(OverlaySpace.spaces(of: panel, mask: 0xF) == [overlay.space], "the panel is in the new Space only") }
            panel?.orderFrontRegardless()
        }
        step(7.2) {
            check(panel?.isVisible == true && drawn(), "after recover the panel still draws")
            finish()
        }
        app.run()
    }
}

// NSApplication.delegate is held unowned — the top-level constant keeps it alive
// for the app's lifetime.
let delegate = MainActor.assumeIsolated { AppDelegate() }

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.delegate = delegate
    // Accessory: no Dock icon, no menu bar takeover. The status item is the only chrome.
    app.setActivationPolicy(.accessory)
    app.run()
}
