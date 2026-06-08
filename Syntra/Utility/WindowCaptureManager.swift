//
//  WindowCaptureManager.swift
//  Syntra
//
//  Screen/context capture for macOS 12.5+. Uses CoreGraphics + Vision so normal
//  prompts can include selected text, visible screen text, and cursor context.
//

import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Vision

struct CaptureTextResult {
    let text: String
    let boundingBoxRaw: CGRect
}

struct ScreenContextSnapshot {
    let image: CGImage
    let imageData: Data?
    let windowBounds: CGRect?
    let cursorLocation: CGPoint
    let ownerName: String
    let windowTitle: String
}

extension NSWorkspace {
    func windowBehindSyntraDetails() -> (AXUIElement, CGWindowID, CGRect, String, String)? {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        for window in windows {
            guard let ownerPID = window[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID != currentPID,
                  let layer = window[kCGWindowLayer as String] as? Int,
                  layer == 0,
                  let windowID = window[kCGWindowNumber as String] as? CGWindowID,
                  let boundsDict = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width > 80,
                  bounds.height > 60 else { continue }

            let appElement = AXUIElementCreateApplication(ownerPID)
            let ownerName = window[kCGWindowOwnerName as String] as? String ?? "Active app"
            let title = window[kCGWindowName as String] as? String ?? ""
            return (appElement, windowID, bounds, ownerName, title)
        }

        return nil
    }

    func windowBehindSyntra() -> (AXUIElement, CGWindowID)? {
        guard let (element, windowID, _, _, _) = windowBehindSyntraDetails() else { return nil }
        return (element, windowID)
    }
}

class WindowCaptureManager {
    static let shared = WindowCaptureManager()
    private init() {}

    func captureMainDisplay() async -> CGImage? {
        if let image = CGWindowListCreateImage(.infinite, [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID, [.bestResolution, .nominalResolution]) {
            return image
        }
        return CGDisplayCreateImage(CGMainDisplayID())
    }

    /// Captures the real app/window underneath Syntra without hiding the Syntra
    /// overlay. This removes visible flicker while still giving AI
    /// the website/document/image the user is looking at.
    func captureWindowBehindSyntra() async -> CGImage? {
        guard let (_, windowID, _, _, _) = NSWorkspace.shared.windowBehindSyntraDetails() else { return nil }
        return CGWindowListCreateImage(
            .null,
            [.optionIncludingWindow],
            windowID,
            [.bestResolution, .nominalResolution, .boundsIgnoreFraming]
        )
    }

    /// Returns CGWindowIDs belonging to the current (Syntra) process — used to
    /// exclude our own overlays from any screen capture.
    private func ownWindowIDs() -> Set<CGWindowID> {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        guard let windows = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { return [] }
        var ids = Set<CGWindowID>()
        for w in windows {
            if let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid == currentPID,
               let wid = w[kCGWindowNumber as String] as? CGWindowID {
                ids.insert(wid)
            }
        }
        return ids
    }

    /// Capture a region while excluding any Syntra-owned windows.
    private func captureRegionExcludingOwnWindows(_ region: CGRect) -> CGImage? {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return CGWindowListCreateImage(region, [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID, [.bestResolution, .nominalResolution])
        }
        // Build an ordered list of window IDs to include (front-to-back), skipping Syntra's own.
        let idsToInclude: [CGWindowID] = windows.compactMap { w in
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != currentPID,
                  let wid = w[kCGWindowNumber as String] as? CGWindowID else { return nil }
            return wid
        }
        guard !idsToInclude.isEmpty else {
            return CGWindowListCreateImage(region, [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID, [.bestResolution, .nominalResolution])
        }
        let pointer = UnsafeMutablePointer<UnsafeRawPointer?>.allocate(capacity: idsToInclude.count)
        defer { pointer.deallocate() }
        for (i, wid) in idsToInclude.enumerated() {
            pointer[i] = UnsafeRawPointer(bitPattern: UInt(wid))
        }
        guard let array = CFArrayCreate(kCFAllocatorDefault, pointer, idsToInclude.count, nil) else {
            return CGWindowListCreateImage(region, [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID, [.bestResolution, .nominalResolution])
        }
        return CGImage(windowListFromArrayScreenBounds: region, windowArray: array, imageOption: [.bestResolution, .nominalResolution])
    }

    func captureCurrentWorkspaceContext(allowSlowFallback: Bool = true) async -> ScreenContextSnapshot? {
        // Let any previous orderOut/show operation reach WindowServer before capture.
        await Task.yield()

        let cursor = NSEvent.mouseLocation

        // Permission diagnostics — log every time so we can see in Console.app
        let preflight = CGPreflightScreenCaptureAccess()
        print("[SyntraCapture] CGPreflightScreenCaptureAccess() = \(preflight)")
        if !preflight {
            print("[SyntraCapture] refusing capture because Screen Recording is not granted")
            return nil
        }

        // Determine the display under the cursor.
        let displayID = displayIDForCursor(cursor)
        let frontApp = visibleAppNameUnderCursor(cursor) ?? visibleFrontmostNonSyntraAppName() ?? "Active app"
        print("[SyntraCapture] visible app at capture time: \(frontApp)")

        // PRIMARY: fast compositor capture. This must run BEFORE Syntra is shown
        // from the global shortcut, so the image is the user's app/site/email — not Syntra.
        if let image = captureRegionExcludingOwnWindows(.infinite) ?? CGWindowListCreateImage(
            .infinite,
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID,
            [.bestResolution, .nominalResolution]
        ) {
            print("[SyntraCapture] CGWindowList primary OK size=\(image.width)x\(image.height)")
            dumpDebugCapture(image, label: "primary-windowlist")
            return ScreenContextSnapshot(
                image: image,
                imageData: nil,
                windowBounds: CGDisplayBounds(displayID),
                cursorLocation: cursor,
                ownerName: frontApp,
                windowTitle: ""
            )
        }

        guard allowSlowFallback else {
            print("[SyntraCapture] skipping slow fallbacks for hotkey pre-capture")
            return nil
        }

        // FALLBACK 1: macOS screenshot utility. This is slower, so keep it out
        // of the normal hotkey path unless CoreGraphics cannot produce a frame.
        if let data = await captureSystemFullScreenData(), let image = cgImage(from: data) {
            print("[SyntraCapture] screencapture OK bytes=\(data.count) size=\(image.width)x\(image.height)")
            dumpDebugModelImageData(data, label: "screencapture-payload")
            return ScreenContextSnapshot(
                image: image,
                imageData: data,
                windowBounds: CGDisplayBounds(displayID),
                cursorLocation: cursor,
                ownerName: frontApp,
                windowTitle: ""
            )
        }
        print("[SyntraCapture] screencapture FAILED; trying display fallback")

        // FALLBACK 2: Capture the entire display under the cursor.
        if let image = CGDisplayCreateImage(displayID) {
            print("[SyntraCapture] CGDisplayCreateImage OK display=\(displayID) size=\(image.width)x\(image.height)")
            dumpDebugCapture(image, label: "display-\(displayID)")
            let bounds = CGDisplayBounds(displayID)
            return ScreenContextSnapshot(
                image: image,
                imageData: nil,
                windowBounds: bounds,
                cursorLocation: cursor,
                ownerName: frontApp,
                windowTitle: ""
            )
        }
        print("[SyntraCapture] CGDisplayCreateImage FAILED for display \(displayID)")

        // FALLBACK 3: Specific window behind Syntra.
        if let (_, windowID, bounds, ownerName, title) = NSWorkspace.shared.windowBehindSyntraDetails(),
           let image = CGWindowListCreateImage(.null, [.optionIncludingWindow], windowID, [.bestResolution, .nominalResolution, .boundsIgnoreFraming]) {
            print("[SyntraCapture] window-behind capture OK owner=\(ownerName) size=\(image.width)x\(image.height)")
            dumpDebugCapture(image, label: "behind-\(ownerName)")
            return ScreenContextSnapshot(image: image, imageData: nil, windowBounds: bounds, cursorLocation: cursor, ownerName: ownerName, windowTitle: title)
        }

        print("[SyntraCapture] ALL capture paths failed")
        return nil
    }

    private func captureSystemFullScreenData() async -> Data? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: ScreenshotCapture.capture(mode: .fullScreenJPEG))
            }
        }
    }

    private func cgImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private func displayIDForCursor(_ cursor: CGPoint) -> CGDirectDisplayID {
        var displayID = CGMainDisplayID()
        var count: UInt32 = 0
        let quartzCursor = quartzPoint(fromAppKitMouseLocation: cursor)
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        if CGGetDisplaysWithPoint(quartzCursor, 16, &ids, &count) == .success, count > 0 {
            displayID = ids[0]
        }
        return displayID
    }

    private func visibleAppNameUnderCursor(_ cursor: CGPoint) -> String? {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let quartzCursor = quartzPoint(fromAppKitMouseLocation: cursor)
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for window in windows {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                  pid != currentPID,
                  let layer = window[kCGWindowLayer as String] as? Int,
                  layer == 0,
                  let boundsDict = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width > 80,
                  bounds.height > 60,
                  bounds.contains(quartzCursor) else { continue }
            return window[kCGWindowOwnerName as String] as? String
        }
        return nil
    }

    private func visibleFrontmostNonSyntraAppName() -> String? {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for window in windows {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                  pid != currentPID,
                  let layer = window[kCGWindowLayer as String] as? Int,
                  layer == 0,
                  let boundsDict = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width > 80,
                  bounds.height > 60 else { continue }
            return window[kCGWindowOwnerName as String] as? String
        }
        return nil
    }

    /// Saves the most recent capture to ~/Library/Caches/Syntra/ so we can
    /// verify it does NOT contain the Syntra overlay itself.
    private func dumpDebugCapture(_ image: CGImage, label: String) {
        let fm = FileManager.default
        guard let cache = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        let dir = cache.appendingPathComponent("Syntra", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("last_capture_\(label).jpg")
        if let data = jpegData(from: image) {
            try? data.write(to: url)
            print("[SyntraCapture] dumped \(image.width)x\(image.height) -> \(url.path)")
        }
    }

    func dumpDebugModelImageData(_ data: Data, label: String = "model-context") {
        let fm = FileManager.default
        guard let cache = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        let dir = cache.appendingPathComponent("Syntra", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("last_capture_\(label).jpg")
        try? data.write(to: url)
        print("[SyntraCapture] dumped model image bytes=\(data.count) -> \(url.path)")
    }

    private func cursorRegionBounds(around cursor: CGPoint) -> CGRect {
        let quartzCursor = quartzPoint(fromAppKitMouseLocation: cursor)
        let screen = NSScreen.screens.first(where: { NSMouseInRect(cursor, $0.frame, false) })?.frame
            ?? NSScreen.main?.frame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let quartzScreenMin = quartzPoint(fromAppKitMouseLocation: CGPoint(x: screen.minX, y: screen.maxY))
        let width = min(screen.width, 1180)
        let height = min(screen.height, 820)
        var rect = CGRect(x: quartzCursor.x - width * 0.34, y: quartzCursor.y - height * 0.28, width: width, height: height)
        rect.origin.x = min(max(rect.origin.x, quartzScreenMin.x), quartzScreenMin.x + screen.width - width)
        rect.origin.y = min(max(rect.origin.y, quartzScreenMin.y), quartzScreenMin.y + screen.height - height)
        return rect
    }

    func jpegData(from cgImage: CGImage, maxDimension: CGFloat = 1600, cursorLocation: CGPoint? = nil, sourceBounds: CGRect? = nil) -> Data? {
        // Encode the exact CGImage returned by WindowServer. Do not redraw with
        // AppKit here: off-main-thread NSImage drawing was producing blank/wallpaper
        // payloads on some machines, which made the model receive no real screen.
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.72,
            kCGImagePropertyOrientation: 1
        ]
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    private func quartzPoint(fromAppKitMouseLocation point: CGPoint) -> CGPoint {
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) else { return point }
        let localYFromBottom = point.y - screen.frame.minY
        let quartzY = screen.frame.minY + (screen.frame.height - localYFromBottom)
        return CGPoint(x: point.x, y: quartzY)
    }

    func performOCR(on image: CGImage) async -> [CaptureTextResult] {
        await withCheckedContinuation { continuation in
            let request = VNRecognizeTextRequest { request, error in
                guard error == nil,
                      let observations = request.results as? [VNRecognizedTextObservation] else {
                    continuation.resume(returning: [])
                    return
                }

                let results = observations.compactMap { observation -> CaptureTextResult? in
                    guard let text = observation.topCandidates(1).first?.string,
                          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                    return CaptureTextResult(text: text, boundingBoxRaw: observation.boundingBox)
                }
                continuation.resume(returning: results)
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true

            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try handler.perform([request])
                } catch {
                    continuation.resume(returning: [])
                }
            }
        }
    }

    func captureAndProcessText() async throws -> [CaptureTextResult] {
        guard let image = await captureMainDisplay() else { return [] }
        return await performOCR(on: image)
    }
}
