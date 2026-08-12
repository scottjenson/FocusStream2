// Screenshot capture spike — see PHASES.md / DECISIONS.md.
//
// Goal: prove ScreenCaptureKit can grab the frontmost app's window on
// demand, at acceptable latency/size, with sane Screen Recording TCC
// behavior across rebuilds (mirroring what Phase 0 already validated for
// Accessibility + Input Monitoring). No storage, no session-model
// integration — this writes JPEGs to a scratch folder and logs to stdout
// only. Throwaway by design.
//
// Mirrors FocusStream's capture tuning (decisions/snapshot_implementation.md):
// downscale to a fixed target width, JPEG re-encode, log resulting size.

import AppKit
import ScreenCaptureKit
import CoreImage
import UniformTypeIdentifiers

setvbuf(stdout, nil, _IOLBF, 0)

print("[shot spike] starting")

// Same fixed-width-not-screen-relative reasoning as FocusStream's
// SNAP_WIDTH: predictable disk cost regardless of display density.
// Starting at FocusStream's current native-card value (1280) since native
// windows are typically viewed at similar or larger on-screen size than a
// browser tab tooltip/card.
let TARGET_WIDTH: CGFloat = 1280
let JPEG_QUALITY: CGFloat = 0.6

let outDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".focusstream2")
    .appendingPathComponent("shot-spike")
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

// MARK: - Screen Recording permission

// CGPreflightScreenCaptureAccess checks without prompting; there is no
// "request" analog the way Accessibility/Input Monitoring have one — the
// system prompts automatically the first time a capture call is actually
// attempted. So we preflight for logging, then just try the real capture
// and let the prompt (if any) happen there.
func checkScreenRecordingPermission() -> Bool {
    let granted = CGPreflightScreenCaptureAccess()
    print("[shot spike] Screen Recording preflight granted: \(granted)")
    return granted
}

_ = checkScreenRecordingPermission()

// MARK: - Frontmost window lookup

// SCShareableContent enumerates capturable windows system-wide; matched
// against NSWorkspace.frontmostApplication the same way Phase 0's
// FrontmostWatcher already keys off frontmost pid, so this spike doesn't
// invent a new identity scheme.
func findFrontmostWindow() async -> SCWindow? {
    guard let frontApp = NSWorkspace.shared.frontmostApplication else {
        print("[shot spike] no frontmost application")
        return nil
    }
    let pid = frontApp.processIdentifier
    let name = frontApp.localizedName ?? "?"

    let content: SCShareableContent
    do {
        content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        )
    } catch {
        print("[shot spike] SCShareableContent fetch failed: \(error)")
        return nil
    }

    // Pick the frontmost app's largest on-screen window — a reasonable
    // proxy for "the window the user is looking at" without pulling in
    // full AX window-list matching for this throwaway spike.
    let candidates = content.windows.filter { $0.owningApplication?.processID == pid }
    let chosen = candidates.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })

    if chosen == nil {
        print("[shot spike] no capturable window found for frontmost app \(name) (pid=\(pid))")
    }
    return chosen
}

// MARK: - Capture + downscale + write

func captureAndSave(window: SCWindow, appLabel: String) async {
    let start = DispatchTime.now()

    let filter = SCContentFilter(desktopIndependentWindow: window)
    let config = SCStreamConfiguration()
    // Capture at native resolution; downscale ourselves below so we control
    // the final size/quality knob explicitly (mirrors FocusStream's
    // capture-then-downscale split).
    config.width = Int(window.frame.width)
    config.height = Int(window.frame.height)
    config.showsCursor = false

    let cgImage: CGImage
    do {
        cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    } catch {
        // Soft-fail, mirroring FocusStream's contract: minimized window,
        // occluded window, or a denied/not-yet-granted TCC prompt all land
        // here. Log and move on — never crash the spike loop.
        print("[shot spike] capture FAILED for \(appLabel): \(error)")
        return
    }

    let captureMs = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000

    let srcWidth = CGFloat(cgImage.width)
    let srcHeight = CGFloat(cgImage.height)
    let scale = min(1.0, TARGET_WIDTH / srcWidth) // never upscale a small window
    let outWidth = max(1, Int(srcWidth * scale))
    let outHeight = max(1, Int(srcHeight * scale))

    let ciImage = CIImage(cgImage: cgImage).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let ciContext = CIContext()
    guard let scaledCG = ciContext.createCGImage(ciImage, from: CGRect(x: 0, y: 0, width: outWidth, height: outHeight)) else {
        print("[shot spike] downscale FAILED for \(appLabel)")
        return
    }

    let rep = NSBitmapImageRep(cgImage: scaledCG)
    guard let jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: JPEG_QUALITY]) else {
        print("[shot spike] JPEG encode FAILED for \(appLabel)")
        return
    }

    let ts = Int64(Date().timeIntervalSince1970 * 1000)
    let safeLabel = appLabel.replacingOccurrences(of: "/", with: "_")
    let fileURL = outDir.appendingPathComponent("\(ts)-\(safeLabel).jpg")
    do {
        try jpegData.write(to: fileURL)
    } catch {
        print("[shot spike] write FAILED: \(error)")
        return
    }

    let totalMs = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
    let kb = jpegData.count / 1024
    print("[shot spike] captured \(appLabel) src=\(Int(srcWidth))x\(Int(srcHeight)) out=\(outWidth)x\(outHeight) captureMs=\(String(format: "%.0f", captureMs)) totalMs=\(String(format: "%.0f", totalMs)) size=\(kb)KB -> \(fileURL.path)")
}

// MARK: - Loop

// Fires one capture on start, then every time the frontmost app changes —
// enough to spot-check latency/quality/failure modes across a handful of
// real daily apps without building any session-model plumbing.
func captureFrontmost() async {
    guard let frontApp = NSWorkspace.shared.frontmostApplication else { return }
    let label = frontApp.localizedName ?? frontApp.bundleIdentifier ?? "unknown"
    guard let window = await findFrontmostWindow() else { return }
    await captureAndSave(window: window, appLabel: label)
}

// SCScreenshotManager.captureImage needs a real NSApplication/WindowServer
// connection — confirmed via isolation testing: a bare `RunLoop.main.run()`
// (what Phase 0's main.swift uses, fine for NSWorkspace/AXUIElement/
// CGEventTap) crashes with `CGS_REQUIRE_INIT` the moment ScreenCaptureKit's
// capture call runs. NSApplication.run() with .accessory activation policy
// (LSUIElement-equivalent: no Dock icon) establishes that connection.
final class SpikeDelegate: NSObject, NSApplicationDelegate {
    var workspaceObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { await captureFrontmost() }
        }

        print("[shot spike] running — capturing on every app switch, Ctrl-C to stop. Output dir: \(outDir.path)")
        Task { await captureFrontmost() } // capture whatever's frontmost at launch too
    }
}

signal(SIGINT) { _ in
    print("[shot spike] stopping")
    exit(0)
}

let app = NSApplication.shared
let delegate = SpikeDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
