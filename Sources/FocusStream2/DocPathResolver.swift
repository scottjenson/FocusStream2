// Phase 3 — best-effort document path resolution via Spotlight recency,
// for sessions where AXDocument came back empty/unavailable (see
// PHASES.md Phase 3 and DECISIONS.md, "'Click to reopen' for app
// sessions"). AXDocument alone covers well under half of real sessions;
// this fills part of the gap for genuinely document-based apps (Acorn,
// TextEdit, Preview, Office apps, etc.) whose window title is close to
// the real filename, without adding any new TCC permission.
//
// Mechanism, validated live 2026-08-13/14 via a standalone spike script
// (spike/scratch/doc_title_resolve.py) before being folded in here:
// macOS updates a file's kMDItemLastUsedDate the moment Launch Services
// actually opens it (confirmed: a shell redirect never sets it; `open -a
// TextEdit file` sets it within ~1s). Spotlight's own index then takes a
// few extra seconds to catch up — measured live at ~8.4s from real open
// to a successful mdfind hit for one real document. So this is a
// same-session, best-effort background resolution: fires shortly after a
// window/title becomes newly relevant, retried a few times on the
// existing 10s heartbeat cadence (SessionManager.accrueHeartbeat), and
// gives up quietly if it never resolves — that session simply has no
// stored path, same as today's behavior for AXDocument-gap apps. A
// session that closes before resolution finishes does NOT block on it
// (Scott's call, 2026-08-13: don't add close-latency for this).
//
// Deliberately narrow: this is a name+recency match, not a guarantee.
// Apps whose window title isn't filename-shaped (Finder's folder names,
// browser tab titles) won't produce a usable fragment and will just keep
// missing — expected, not a bug to chase further here.

import Foundation

enum DocPathResolver {
    // Strips common app-added window-title suffixes ("file.txt — AppName",
    // "file.txt - AppName") to get a filename-shaped fragment to search
    // on. Deliberately crude — matches the probe script this was
    // validated with.
    static func filenameFragment(fromTitle title: String) -> String {
        for sep in [" — ", " – ", " - ", "|"] {
            if let range = title.range(of: sep) {
                return String(title[title.startIndex..<range.lowerBound])
                    .trimmingCharacters(in: .whitespaces)
            }
        }
        return title.trimmingCharacters(in: .whitespaces)
    }

    // Runs a single mdfind lookup for a file matching `fragment` whose
    // kMDItemLastUsedDate falls within the last `lookbackSeconds`. Returns
    // the first match, if any. Best-effort/soft-fail: any process or query
    // error just returns nil, same contract as SnapshotCapture.
    static func resolve(fragment: String, lookbackSeconds: Double = 60) async -> String? {
        guard !fragment.isEmpty else { return nil }

        let cutoff = Date().addingTimeInterval(-lookbackSeconds)
        let formatter = ISO8601DateFormatter()
        let cutoffString = formatter.string(from: cutoff)
        let query = "kMDItemFSName == \"\(fragment)*\"cd && kMDItemLastUsedDate >= $time.iso(\"\(cutoffString)\")"

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        process.arguments = [query]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe() // discard

        do {
            try process.run()
        } catch {
            print("[NC docpath] mdfind launch failed: \(error)")
            return nil
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard let output = String(data: data, encoding: .utf8) else { return nil }
        let lines = output.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        return lines.first
    }
}
