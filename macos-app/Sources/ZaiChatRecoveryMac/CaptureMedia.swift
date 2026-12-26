// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// Native macOS 26+ Multi-Display Screen Capture, Multi-Camera Capture
// (Built-in FaceTime, Continuity Camera iPhone/iPad, Desk View, External USB/UVC),
// Clipboard Image Import, and Non-Destructive Region Crop / Highlight Markup.

import AppKit
@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Where a Captured Screenshot or Camera Photo Should Land

enum CaptureDestination: Equatable, Hashable, Sendable {
    case activeQueryComposer
    case cherryPickBasket
}

// MARK: - Persistent Vault Captures Directory Helper

enum VaultCaptureStore {
    static func capturesDirectory(under backupRoot: URL) -> URL {
        let dir = backupRoot.appendingPathComponent("Captures", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func makeCaptureFileURL(prefix: String, ext: String = "png", under backupRoot: URL) -> URL {
        let dir = capturesDirectory(under: backupRoot)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let stamp = formatter.string(from: Date())
        let cleanPrefix = prefix
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var candidate = dir.appendingPathComponent("\(cleanPrefix) \(stamp).\(ext)")
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(cleanPrefix) \(stamp) (\(suffix)).\(ext)")
            suffix += 1
        }
        return candidate
    }

    static func savePNG(_ cgImage: CGImage, prefix: String, under backupRoot: URL) throws -> URL {
        let outURL = makeCaptureFileURL(prefix: prefix, ext: "png", under: backupRoot)
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "VaultCaptureStore", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Could not encode captured image as PNG."
            ])
        }
        try data.write(to: outURL, options: .atomic)
        return outURL
    }

    static func saveJPEG(_ cgImage: CGImage, prefix: String, quality: Double = 0.88, under backupRoot: URL) throws -> URL {
        let outURL = makeCaptureFileURL(prefix: prefix, ext: "jpg", under: backupRoot)
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let data = rep.representation(using: .jpeg, properties: [.compressionFactor: quality]) else {
            throw NSError(domain: "VaultCaptureStore", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Could not encode camera photo as JPEG."
            ])
        }
        try data.write(to: outURL, options: .atomic)
        return outURL
    }

    static func imagePixelDimensions(at url: URL) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else {
            return nil
        }
        return (w, h)
    }
}

// MARK: - Connected Display Metadata & Multi-Display Screen Capture Service

struct ConnectedMacDisplay: Identifiable, Hashable, Sendable {
    var id: UInt32 { displayID }
    let index: Int                    // 1-based index matching `/usr/sbin/screencapture -D <index>`
    let displayID: CGDirectDisplayID
    let name: String
    let framePoints: CGRect
    let pixelWidth: Int
    let pixelHeight: Int
    let scaleFactor: Double

    var resolutionSummary: String {
        "\(pixelWidth)×\(pixelHeight)"
    }

    var menuTitle: String {
        if index == 1 {
            return "\(name) (\(resolutionSummary) · Main)"
        }
        return "\(name) (\(resolutionSummary))"
    }
}

enum ScreenInteractiveMode: String, Sendable {
    case portionCrosshair = "Portion of Any Display"
    case singleWindow = "Single Window"
}

enum MacScreenCaptureService {
    private static let screencaptureBin = URL(fileURLWithPath: "/usr/sbin/screencapture")

    @MainActor
    static func connectedDisplays() -> [ConnectedMacDisplay] {
        NSScreen.screens.enumerated().map { idx, screen in
            let num = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? UInt32(idx + 1)
            let scale = Double(screen.backingScaleFactor)
            let pw = max(1, Int(round(screen.frame.width * screen.backingScaleFactor)))
            let ph = max(1, Int(round(screen.frame.height * screen.backingScaleFactor)))
            let rawName = screen.localizedName.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = rawName.isEmpty ? "Display \(idx + 1)" : rawName
            return ConnectedMacDisplay(
                index: idx + 1,
                displayID: num,
                name: label,
                framePoints: screen.frame,
                pixelWidth: pw,
                pixelHeight: ph,
                scaleFactor: scale
            )
        }
    }

    /// Launches macOS's native multi-display crosshair (`screencapture -i`) or window picker (`-i -W`),
    /// optionally hiding app windows while selecting so any underlying window on any display is unobstructed.
    @MainActor
    static func captureInteractively(
        mode: ScreenInteractiveMode,
        hideAppWhileSelecting: Bool = true,
        delaySeconds: Int = 0,
        backupRoot: URL
    ) async throws -> URL? {
        let outURL = VaultCaptureStore.makeCaptureFileURL(
            prefix: mode == .singleWindow ? "Window Capture" : "Screen Selection",
            ext: "png",
            under: backupRoot
        )

        var hiddenWindows: [NSWindow] = []
        if hideAppWhileSelecting {
            for win in NSApplication.shared.windows where win.isVisible {
                hiddenWindows.append(win)
                win.orderOut(nil)
            }
            // Give WindowServer ~180ms to finish compositing the underlying desktop across all displays
            try? await Task.sleep(nanoseconds: 180_000_000)
        }

        defer {
            for win in hiddenWindows {
                win.makeKeyAndOrderFront(nil)
            }
            if !hiddenWindows.isEmpty {
                NSApplication.shared.activate(ignoringOtherApps: true)
            }
        }

        var args = ["-i", "-x"]
        if mode == .singleWindow {
            args.append("-W")
        }
        if delaySeconds > 0 {
            args.append(contentsOf: ["-T", "\(delaySeconds)"])
        }
        args.append(outURL.path)

        let exitCode = try await runScreenCaptureProcess(arguments: args)
        guard exitCode == 0,
              FileManager.default.fileExists(atPath: outURL.path),
              ((try? FileManager.default.attributesOfItem(atPath: outURL.path)[.size] as? Int64) ?? 0) > 0 else {
            try? FileManager.default.removeItem(at: outURL)
            return nil // User pressed Esc to cancel
        }
        return outURL
    }

    /// Captures an entire specific connected Mac display (`1...N`), trying `ScreenCaptureKit` first
    /// (excluding our own app if requested) and falling back to `/usr/sbin/screencapture -D <index>`.
    @MainActor
    static func captureFullDisplay(
        _ display: ConnectedMacDisplay,
        excludeOwnApp: Bool = true,
        backupRoot: URL
    ) async throws -> URL? {
        // Attempt crisp ScreenCaptureKit capture first (allows excluding our own app without flickering!)
        if let cgImage = try? await captureDisplayCGImageViaSCK(displayID: display.displayID, excludeOwnApp: excludeOwnApp) {
            return try VaultCaptureStore.savePNG(cgImage, prefix: "Display - \(display.name)", under: backupRoot)
        }

        // Fallback to `/usr/sbin/screencapture -x -D <index>`
        let outURL = VaultCaptureStore.makeCaptureFileURL(prefix: "Display - \(display.name)", ext: "png", under: backupRoot)
        var hiddenWindows: [NSWindow] = []
        if excludeOwnApp {
            for win in NSApplication.shared.windows where win.isVisible {
                hiddenWindows.append(win)
                win.orderOut(nil)
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        defer {
            for win in hiddenWindows {
                win.makeKeyAndOrderFront(nil)
            }
            if !hiddenWindows.isEmpty {
                NSApplication.shared.activate(ignoringOtherApps: true)
            }
        }

        let code = try await runScreenCaptureProcess(arguments: ["-x", "-D", "\(display.index)", outURL.path])
        guard code == 0,
              FileManager.default.fileExists(atPath: outURL.path),
              ((try? FileManager.default.attributesOfItem(atPath: outURL.path)[.size] as? Int64) ?? 0) > 0 else {
            try? FileManager.default.removeItem(at: outURL)
            return nil
        }
        return outURL
    }

    /// Captures a live `CGImage` preview of a specific display via `ScreenCaptureKit` for the interactive Screen Studio cropper.
    static func captureDisplayCGImageViaSCK(displayID: CGDirectDisplayID, excludeOwnApp: Bool) async throws -> CGImage {
        let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scDisplay = shareable.displays.first(where: { $0.displayID == displayID }) ?? shareable.displays.first else {
            throw NSError(domain: "MacScreenCaptureService", code: 404, userInfo: [
                NSLocalizedDescriptionKey: "No active Mac display found for capture."
            ])
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = excludeOwnApp
            ? shareable.applications.filter { $0.processID == ownPID }
            : []
        let filter = SCContentFilter(display: scDisplay, excludingApplications: excludedApps, exceptingWindows: [])
        let config = SCStreamConfiguration()
        // Render at native Retina pixel density when available
        let scale = await MainActor.run {
            NSScreen.screens.first(where: {
                (($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value) == scDisplay.displayID
            })?.backingScaleFactor ?? 2.0
        }
        config.width = max(1, Int(CGFloat(scDisplay.width) * scale))
        config.height = max(1, Int(CGFloat(scDisplay.height) * scale))
        config.showsCursor = false
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    static func openScreenRecordingPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Clipboard Screenshot / Image Import

    @MainActor
    static func clipboardContainsImage() -> Bool {
        let pb = NSPasteboard.general
        if pb.canReadObject(forClasses: [NSImage.self], options: nil) {
            return true
        }
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL] {
            return urls.contains {
                AttachmentCategory.classify(name: $0.lastPathComponent, kind: "file", mimeType: nil) == .image
            }
        }
        return false
    }

    @MainActor
    static func saveClipboardImage(under backupRoot: URL) -> URL? {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL],
           let imgFile = urls.first(where: {
               FileManager.default.fileExists(atPath: $0.path)
                   && AttachmentCategory.classify(name: $0.lastPathComponent, kind: "file", mimeType: nil) == .image
           }) {
            let dest = VaultCaptureStore.makeCaptureFileURL(
                prefix: "Clipboard - \(imgFile.deletingPathExtension().lastPathComponent)",
                ext: imgFile.pathExtension.isEmpty ? "png" : imgFile.pathExtension,
                under: backupRoot
            )
            if (try? FileManager.default.copyItem(at: imgFile, to: dest)) != nil {
                return dest
            }
        }

        guard let images = pb.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
              let first = images.first,
              let cg = first.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        return try? VaultCaptureStore.savePNG(cg, prefix: "Clipboard Screenshot", under: backupRoot)
    }

    private static func runScreenCaptureProcess(arguments: [String]) async throws -> Int32 {
        try await withCheckedThrowingContinuation { continuation in
            let proc = Process()
            proc.executableURL = screencaptureBin
            proc.arguments = arguments
            proc.terminationHandler = { finished in
                continuation.resume(returning: finished.terminationStatus)
            }
            do {
                try proc.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

// MARK: - Pure CoreGraphics Region Crop, Rotation, Mirror-Fix & Highlight Markup Engine

enum ImageRegionEditor {
    /// Applies normalized `[0, 1]` top-left crop, optional 90-degree clockwise turns (`0...3`),
    /// horizontal flip (handy for mirrored webcams), and normalized red callout rectangles.
    static func renderEditedImage(
        sourceURL: URL,
        cropNormalizedTopLeft: CGRect? = nil,
        quarterTurnsClockwise: Int = 0,
        flipHorizontal: Bool = false,
        highlightBoxesTopLeft: [CGRect] = [],
        outputURL: URL
    ) throws {
        guard let src = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let baseCG = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw NSError(domain: "ImageRegionEditor", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Could not read source image for editing."
            ])
        }

        let edited = try applyEdits(
            to: baseCG,
            cropNormalizedTopLeft: cropNormalizedTopLeft,
            quarterTurnsClockwise: quarterTurnsClockwise,
            flipHorizontal: flipHorizontal,
            highlightBoxesTopLeft: highlightBoxesTopLeft
        )

        let ext = outputURL.pathExtension.lowercased()
        let rep = NSBitmapImageRep(cgImage: edited)
        let encoded: Data?
        if ext == "jpg" || ext == "jpeg" {
            encoded = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.90])
        } else {
            encoded = rep.representation(using: .png, properties: [:])
        }
        guard let data = encoded else {
            throw NSError(domain: "ImageRegionEditor", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Failed to encode edited image."
            ])
        }
        try data.write(to: outputURL, options: .atomic)
    }

    static func applyEdits(
        to baseCG: CGImage,
        cropNormalizedTopLeft: CGRect? = nil,
        quarterTurnsClockwise: Int = 0,
        flipHorizontal: Bool = false,
        highlightBoxesTopLeft: [CGRect] = []
    ) throws -> CGImage {
        // 1. Optional normalized crop (top-left origin: 0,0 = top-left; 1,1 = bottom-right, matching CGImage.cropping!)
        var workingCG = baseCG
        if let crop = cropNormalizedTopLeft {
            let clampedX = max(0.0, min(0.99, crop.origin.x))
            let clampedY = max(0.0, min(0.99, crop.origin.y))
            let clampedW = max(0.01, min(1.0 - clampedX, crop.size.width))
            let clampedH = max(0.01, min(1.0 - clampedY, crop.size.height))
            let pixelRect = CGRect(
                x: floor(clampedX * CGFloat(baseCG.width)),
                y: floor(clampedY * CGFloat(baseCG.height)),
                width: max(1, round(clampedW * CGFloat(baseCG.width))),
                height: max(1, round(clampedH * CGFloat(baseCG.height)))
            )
            if let cropped = baseCG.cropping(to: pixelRect) {
                workingCG = cropped
            }
        }

        // 2. Orientation transform (quarter turns clockwise + optional horizontal flip) + highlight rectangles
        let turns = ((quarterTurnsClockwise % 4) + 4) % 4
        let srcW = workingCG.width
        let srcH = workingCG.height
        let dstW = (turns % 2 == 1) ? srcH : srcW
        let dstH = (turns % 2 == 1) ? srcW : srcH

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: max(1, dstW),
            height: max(1, dstH),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "ImageRegionEditor", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Failed to allocate CoreGraphics bitmap context."
            ])
        }

        ctx.saveGState()
        // Move origin to center, apply flip & clockwise rotation, then draw source image centered
        ctx.translateBy(x: CGFloat(dstW) / 2.0, y: CGFloat(dstH) / 2.0)
        if flipHorizontal {
            ctx.scaleBy(x: -1.0, y: 1.0)
        }
        if turns != 0 {
            ctx.rotate(by: -CGFloat(turns) * (.pi / 2.0))
        }
        ctx.draw(
            workingCG,
            in: CGRect(x: -CGFloat(srcW) / 2.0, y: -CGFloat(srcH) / 2.0, width: CGFloat(srcW), height: CGFloat(srcH))
        )
        ctx.restoreGState()

        // 3. Draw normalized red highlight boxes (specified in top-left normalized coordinates of the post-transform canvas)
        if !highlightBoxesTopLeft.isEmpty {
            let strokeWidth = max(3.0, round(CGFloat(min(dstW, dstH)) * 0.005))
            ctx.setStrokeColor(CGColor(srgbRed: 0.95, green: 0.18, blue: 0.20, alpha: 0.95))
            ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.18, blue: 0.20, alpha: 0.08))
            ctx.setLineWidth(strokeWidth)

            for box in highlightBoxesTopLeft where box.width > 0.005 && box.height > 0.005 {
                // Convert top-left normalized [0,1] into CoreGraphics bottom-left pixel coordinates
                let px = box.origin.x * CGFloat(dstW)
                let pw = box.size.width * CGFloat(dstW)
                let ph = box.size.height * CGFloat(dstH)
                let py = CGFloat(dstH) - (box.origin.y * CGFloat(dstH)) - ph
                let rect = CGRect(x: px, y: py, width: pw, height: ph)
                ctx.fill(rect)
                ctx.stroke(rect)
            }
        }

        guard let finalImage = ctx.makeImage() else {
            throw NSError(domain: "ImageRegionEditor", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Failed to finalize edited CGImage."
            ])
        }
        return finalImage
    }
}

// MARK: - Multi-Camera Discovery & Live Capture Engine (Built-In, Continuity iPhone/iPad, Desk View, USB)

struct MacCameraDeviceInfo: Identifiable, Hashable, Sendable {
    enum Kind: String, Sendable {
        case builtIn = "Built-in Mac Camera"
        case continuity = "iPhone / iPad Continuity Camera"
        case deskView = "Desk View (Overhead Document)"
        case external = "External / USB Camera"
    }

    let id: String              // AVCaptureDevice.uniqueID
    let name: String            // AVCaptureDevice.localizedName
    let kind: Kind
    let modelID: String

    var symbolName: String {
        switch kind {
        case .builtIn: return "laptopcomputer"
        case .continuity: return "iphone.rear.camera"
        case .deskView: return "doc.viewfinder"
        case .external: return "web.camera"
        }
    }

    var displayLabel: String {
        if name.localizedCaseInsensitiveContains("desk view") || kind != .deskView {
            return "\(name) · \(kind.rawValue)"
        }
        return "\(name) (Desk View)"
    }
}

private final class PhotoCaptureDelegateBox: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    var onComplete: (@Sendable (Data?, (any Error)?) -> Void)?

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: (any Error)?) {
        let data = photo.fileDataRepresentation()
        onComplete?(data, error)
    }
}

private final class LatestVideoFrameBox: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let ciContext = CIContext()
    private var latestCGImage: CGImage?

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cg = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return }
        lock.lock()
        latestCGImage = cg
        lock.unlock()
    }

    func currentFrame() -> CGImage? {
        lock.lock()
        defer { lock.unlock() }
        return latestCGImage
    }
}

@MainActor
@Observable
final class MacCameraController {
    enum PermissionState: Equatable {
        case unknown
        case authorized
        case denied
    }

    var availableCameras: [MacCameraDeviceInfo] = []
    var selectedCameraID: String = ""
    var permissionState: PermissionState = .unknown
    var isRunning: Bool = false
    var isCapturingPhoto: Bool = false
    var countdownRemaining: Int = 0
    var mirrorPreview: Bool = true
    var keepSavedPhotoMirrored: Bool = false
    var statusError: String? = nil
    var capturedURLs: [URL] = []

    nonisolated let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "org.dpark.zai-chat-recovery.camera-session")
    nonisolated private let photoOutput = AVCapturePhotoOutput()
    nonisolated private let videoFallbackOutput = AVCaptureVideoDataOutput()
    private let latestFrameBox = LatestVideoFrameBox()
    private var activePhotoDelegate: PhotoCaptureDelegateBox? = nil
    private var connectObserver: (any NSObjectProtocol)? = nil
    private var disconnectObserver: (any NSObjectProtocol)? = nil

    static func discoverAllCameras() -> [MacCameraDeviceInfo] {
        let types: [AVCaptureDevice.DeviceType] = [
            .builtInWideAngleCamera,
            .continuityCamera,
            .deskViewCamera,
            .external
        ]
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: types,
            mediaType: .video,
            position: .unspecified
        )
        return discovery.devices.map { dev in
            let kind: MacCameraDeviceInfo.Kind
            switch dev.deviceType {
            case .continuityCamera:
                kind = .continuity
            case .deskViewCamera:
                kind = .deskView
            case .external:
                kind = .external
            default:
                kind = .builtIn
            }
            return MacCameraDeviceInfo(
                id: dev.uniqueID,
                name: dev.localizedName,
                kind: kind,
                modelID: dev.modelID
            )
        }
    }

    func refreshCameras() {
        let found = Self.discoverAllCameras()
        availableCameras = found
        if selectedCameraID.isEmpty || !found.contains(where: { $0.id == selectedCameraID }) {
            // Prefer Continuity Camera or Built-in Wide Angle as initial default
            selectedCameraID = found.first(where: { $0.kind == .builtIn })?.id
                ?? found.first?.id
                ?? ""
        }
        // Desk View & rear/external cameras shouldn't mirror preview by default
        if let current = found.first(where: { $0.id == selectedCameraID }) {
            mirrorPreview = (current.kind == .builtIn)
        }
    }

    func startObservingAndPreview() async {
        refreshCameras()
        registerHotPlugObserversIfNeeded()

        let auth = AVCaptureDevice.authorizationStatus(for: .video)
        switch auth {
        case .authorized:
            permissionState = .authorized
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            permissionState = granted ? .authorized : .denied
        case .denied, .restricted:
            permissionState = .denied
        @unknown default:
            permissionState = .denied
        }

        guard permissionState == .authorized else { return }
        refreshCameras()
        guard !selectedCameraID.isEmpty else {
            statusError = "No camera detected. Connect a USB camera or bring your iPhone nearby for Continuity Camera."
            return
        }
        switchToCamera(id: selectedCameraID)
    }

    func switchToCamera(id: String) {
        selectedCameraID = id
        statusError = nil
        if let cam = availableCameras.first(where: { $0.id == id }) {
            mirrorPreview = (cam.kind == .builtIn)
        }
        guard permissionState == .authorized else { return }

        let targetID = id
        let capSession = session
        let pOut = photoOutput
        let vOut = videoFallbackOutput
        let frameDelegate = latestFrameBox

        sessionQueue.async {
            capSession.beginConfiguration()
            if capSession.canSetSessionPreset(.photo) {
                capSession.sessionPreset = .photo
            } else if capSession.canSetSessionPreset(.high) {
                capSession.sessionPreset = .high
            }

            for input in capSession.inputs {
                capSession.removeInput(input)
            }
            for output in capSession.outputs {
                capSession.removeOutput(output)
            }

            guard let device = AVCaptureDevice(uniqueID: targetID) else {
                capSession.commitConfiguration()
                Task { @MainActor in
                    self.statusError = "Selected camera is no longer available."
                    self.isRunning = false
                }
                return
            }

            do {
                let input = try AVCaptureDeviceInput(device: device)
                if capSession.canAddInput(input) {
                    capSession.addInput(input)
                }
                if capSession.canAddOutput(pOut) {
                    capSession.addOutput(pOut)
                }
                vOut.alwaysDiscardsLateVideoFrames = true
                vOut.setSampleBufferDelegate(frameDelegate, queue: DispatchQueue(label: "org.dpark.zai.camera-frames"))
                if capSession.canAddOutput(vOut) {
                    capSession.addOutput(vOut)
                }
                capSession.commitConfiguration()

                if !capSession.isRunning {
                    capSession.startRunning()
                }
                let running = capSession.isRunning
                Task { @MainActor in
                    self.isRunning = running
                }
            } catch {
                capSession.commitConfiguration()
                let msg = error.localizedDescription
                Task { @MainActor in
                    self.statusError = "Could not start camera: \(msg)"
                    self.isRunning = false
                }
            }
        }
    }

    func stopPreview() {
        removeHotPlugObservers()
        let capSession = session
        sessionQueue.async {
            if capSession.isRunning {
                capSession.stopRunning()
            }
        }
        isRunning = false
    }

    func snapPhoto(delaySeconds: Int = 0, backupRoot: URL) async {
        guard !isCapturingPhoto, permissionState == .authorized else { return }
        isCapturingPhoto = true
        statusError = nil
        defer {
            isCapturingPhoto = false
            countdownRemaining = 0
        }

        if delaySeconds > 0 {
            for sec in stride(from: delaySeconds, through: 1, by: -1) {
                countdownRemaining = sec
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            countdownRemaining = 0
        }

        let camName = availableCameras.first(where: { $0.id == selectedCameraID })?.name ?? "Camera"
        let shouldFlip = keepSavedPhotoMirrored && mirrorPreview

        // 1. Try high-resolution still capture via AVCapturePhotoOutput
        let photoData: Data? = await withCheckedContinuation { continuation in
            let delegateBox = PhotoCaptureDelegateBox()
            self.activePhotoDelegate = delegateBox
            delegateBox.onComplete = { data, _ in
                continuation.resume(returning: data)
            }
            let pOut = self.photoOutput
            let capSession = self.session
            self.sessionQueue.async {
                guard capSession.isRunning, !pOut.connections.isEmpty else {
                    continuation.resume(returning: nil)
                    return
                }
                let settings = AVCapturePhotoSettings()
                pOut.capturePhoto(with: settings, delegate: delegateBox)
            }
        }
        activePhotoDelegate = nil

        if let data = photoData,
           let src = CGImageSourceCreateWithData(data as CFData, nil),
           let rawCG = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            do {
                let finalCG = shouldFlip
                    ? try ImageRegionEditor.applyEdits(to: rawCG, flipHorizontal: true)
                    : rawCG
                let saved = try VaultCaptureStore.saveJPEG(finalCG, prefix: "Camera - \(camName)", under: backupRoot)
                capturedURLs.append(saved)
                NSSound(named: NSSound.Name("Tink"))?.play()
                return
            } catch {
                statusError = error.localizedDescription
                return
            }
        }

        // 2. Fallback to latest live video frame (supports virtual cameras & HDMI capture cards without still triggers)
        if let frameCG = latestFrameBox.currentFrame() {
            do {
                let finalCG = shouldFlip
                    ? try ImageRegionEditor.applyEdits(to: frameCG, flipHorizontal: true)
                    : frameCG
                let saved = try VaultCaptureStore.saveJPEG(finalCG, prefix: "Camera - \(camName)", under: backupRoot)
                capturedURLs.append(saved)
                NSSound(named: NSSound.Name("Tink"))?.play()
                return
            } catch {
                statusError = error.localizedDescription
                return
            }
        }

        statusError = "Camera frame wasn't ready yet — wait a moment for the preview and try again."
    }

    static func openCameraPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }

    private func registerHotPlugObserversIfNeeded() {
        guard connectObserver == nil else { return }
        connectObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasConnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshCameras() }
        }
        disconnectObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let prev = self.selectedCameraID
                self.refreshCameras()
                if self.selectedCameraID != prev, !self.selectedCameraID.isEmpty {
                    self.switchToCamera(id: self.selectedCameraID)
                }
            }
        }
    }

    private func removeHotPlugObservers() {
        if let connectObserver {
            NotificationCenter.default.removeObserver(connectObserver)
            self.connectObserver = nil
        }
        if let disconnectObserver {
            NotificationCenter.default.removeObserver(disconnectObserver)
            self.disconnectObserver = nil
        }
    }
}

// MARK: - AppKit Live Camera Preview Layer Bridge

struct CameraLivePreviewView: NSViewRepresentable {
    let session: AVCaptureSession
    let isMirrored: Bool

    final class PreviewHostView: NSView {
        let previewLayer = AVCaptureVideoPreviewLayer()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
            previewLayer.videoGravity = .resizeAspect
            layer?.addSublayer(previewLayer)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            previewLayer.frame = bounds
            CATransaction.commit()
        }
    }

    func makeNSView(context: Context) -> PreviewHostView {
        let view = PreviewHostView()
        view.previewLayer.session = session
        applyMirroring(to: view.previewLayer)
        return view
    }

    func updateNSView(_ nsView: PreviewHostView, context: Context) {
        if nsView.previewLayer.session !== session {
            nsView.previewLayer.session = session
        }
        applyMirroring(to: nsView.previewLayer)
    }

    private func applyMirroring(to layer: AVCaptureVideoPreviewLayer) {
        if let conn = layer.connection, conn.isVideoMirroringSupported {
            conn.automaticallyAdjustsVideoMirroring = false
            conn.isVideoMirrored = isMirrored
        }
    }
}

// MARK: - Interactive Crop, Rotate, Flip & Red-Box Highlight Sheet

struct ImageCropAndMarkupSheet: View {
    let sourceURL: URL
    let backupRoot: URL
    let onSaveEdited: (URL) -> Void
    @Environment(\.dismiss) private var dismiss

    enum DragTool: String, CaseIterable, Identifiable {
        case crop = "Crop Portion"
        case highlight = "Red Highlight Box"
        var id: String { rawValue }
    }

    @ViewState private var baseImage: NSImage? = nil
    @ViewState private var activeTool: DragTool = .crop
    @ViewState private var cropRectNormalized: CGRect? = nil
    @ViewState private var highlightBoxes: [CGRect] = []
    @ViewState private var quarterTurns: Int = 0
    @ViewState private var flipHorizontal: Bool = false
    @ViewState private var dragStart: CGPoint? = nil
    @ViewState private var liveDragRect: CGRect? = nil
    @ViewState private var errorMessage: String? = nil

    private var previewCGImage: CGImage? {
        guard let src = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        return try? ImageRegionEditor.applyEdits(
            to: cg,
            cropNormalizedTopLeft: nil,
            quarterTurnsClockwise: quarterTurns,
            flipHorizontal: flipHorizontal,
            highlightBoxesTopLeft: []
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Crop, Rotate, or Highlight Capture")
                        .font(.title3.bold())
                    Text("Drag to keep only the exact portion you want, or draw a red box around what the AI should focus on.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Tool", selection: $activeTool) {
                    ForEach(DragTool.allCases) { tool in
                        Text(tool.rawValue).tag(tool)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 260)
            }

            // Transform & Reset Toolbar
            HStack(spacing: 8) {
                Button {
                    quarterTurns = (quarterTurns + 3) % 4
                } label: {
                    Label("Rotate Left", systemImage: "rotate.left")
                }
                .controlSize(.small)

                Button {
                    quarterTurns = (quarterTurns + 1) % 4
                } label: {
                    Label("Rotate Right", systemImage: "rotate.right")
                }
                .controlSize(.small)

                Button {
                    flipHorizontal.toggle()
                } label: {
                    Label("Flip Horizontal", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                }
                .controlSize(.small)

                Divider().frame(height: 16)

                if cropRectNormalized != nil {
                    Button("Reset Crop") {
                        cropRectNormalized = nil
                    }
                    .controlSize(.small)
                }

                if !highlightBoxes.isEmpty {
                    Button("Undo Highlight") {
                        _ = highlightBoxes.popLast()
                    }
                    .controlSize(.small)
                    Button("Clear Highlights") {
                        highlightBoxes.removeAll()
                    }
                    .controlSize(.small)
                }

                Spacer()
            }

            // Interactive Canvas
            GeometryReader { geo in
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.black.opacity(0.86))

                    if let cg = previewCGImage {
                        let imgSize = CGSize(width: cg.width, height: cg.height)
                        let fitted = aspectFitRect(imageSize: imgSize, in: geo.size.insetBy(dx: 12, dy: 12))

                        Image(decorative: cg, scale: 1.0)
                            .resizable()
                            .frame(width: fitted.width, height: fitted.height)
                            .position(x: fitted.midX, y: fitted.midY)

                        // Existing Crop Overlay
                        if let crop = (activeTool == .crop ? (liveDragRect ?? cropRectNormalized) : cropRectNormalized) {
                            let r = denormalize(crop, in: fitted)
                            Rectangle()
                                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [6, 4]))
                                .background(Color.accentColor.opacity(0.10))
                                .frame(width: r.width, height: r.height)
                                .position(x: r.midX, y: r.midY)
                        }

                        // Highlight Boxes Overlay
                        let allHighlights = highlightBoxes + (activeTool == .highlight && liveDragRect != nil ? [liveDragRect!] : [])
                        ForEach(allHighlights.indices, id: \.self) { idx in
                            let hr = denormalize(allHighlights[idx], in: fitted)
                            Rectangle()
                                .stroke(Color.red, lineWidth: 3)
                                .background(Color.red.opacity(0.10))
                                .frame(width: hr.width, height: hr.height)
                                .position(x: hr.midX, y: hr.midY)
                        }

                        // Transparent Drag Gesture Surface over Fitted Image
                        Color.clear
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 4)
                                    .onChanged { val in
                                        let start = dragStart ?? val.startLocation
                                        dragStart = start
                                        if let norm = normalizedRect(from: start, to: val.location, inside: fitted) {
                                            liveDragRect = norm
                                        }
                                    }
                                    .onEnded { val in
                                        if let start = dragStart,
                                           let norm = normalizedRect(from: start, to: val.location, inside: fitted),
                                           norm.width > 0.015, norm.height > 0.015 {
                                            if activeTool == .crop {
                                                cropRectNormalized = norm
                                            } else {
                                                highlightBoxes.append(norm)
                                            }
                                        }
                                        dragStart = nil
                                        liveDragRect = nil
                                    }
                            )
                    } else {
                        ContentUnavailableView("Unable to Load Image", systemImage: "photo")
                    }
                }
            }
            .frame(minHeight: 390)

            if let err = errorMessage {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Text("Original capture stays untouched; edits save a clean copy for your query.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Use Edited Capture") {
                    saveEditedAndClose()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 780, height: 560)
        .onAppear {
            baseImage = NSImage(contentsOf: sourceURL)
        }
    }

    private func saveEditedAndClose() {
        do {
            guard let src = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
                  let rawCG = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                errorMessage = "Could not load original image."
                return
            }
            // First apply orientation transforms so normalized crop & highlight coordinates match the preview canvas!
            let orientedCG = try ImageRegionEditor.applyEdits(
                to: rawCG,
                cropNormalizedTopLeft: nil,
                quarterTurnsClockwise: quarterTurns,
                flipHorizontal: flipHorizontal,
                highlightBoxesTopLeft: highlightBoxes
            )
            let finalCG = try ImageRegionEditor.applyEdits(
                to: orientedCG,
                cropNormalizedTopLeft: cropRectNormalized,
                quarterTurnsClockwise: 0,
                flipHorizontal: false,
                highlightBoxesTopLeft: []
            )
            let outURL = try VaultCaptureStore.savePNG(finalCG, prefix: "Edited Capture", under: backupRoot)
            onSaveEdited(outURL)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func aspectFitRect(imageSize: CGSize, in bounds: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(
            x: bounds.minX + (bounds.width - w) / 2.0,
            y: bounds.minY + (bounds.height - h) / 2.0,
            width: w,
            height: h
        )
    }

    private func normalizedRect(from p1: CGPoint, to p2: CGPoint, inside rect: CGRect) -> CGRect? {
        guard rect.width > 1, rect.height > 1 else { return nil }
        let x1 = max(0.0, min(1.0, (p1.x - rect.minX) / rect.width))
        let y1 = max(0.0, min(1.0, (p1.y - rect.minY) / rect.height))
        let x2 = max(0.0, min(1.0, (p2.x - rect.minX) / rect.width))
        let y2 = max(0.0, min(1.0, (p2.y - rect.minY) / rect.height))
        return CGRect(
            x: min(x1, x2),
            y: min(y1, y2),
            width: abs(x2 - x1),
            height: abs(y2 - y1)
        )
    }

    private func denormalize(_ norm: CGRect, in rect: CGRect) -> CGRect {
        CGRect(
            x: rect.minX + norm.origin.x * rect.width,
            y: rect.minY + norm.origin.y * rect.height,
            width: norm.size.width * rect.width,
            height: norm.size.height * rect.height
        )
    }
}

private extension CGSize {
    func insetBy(dx: CGFloat, dy: CGFloat) -> CGRect {
        CGRect(x: dx, y: dy, width: max(1, width - dx * 2), height: max(1, height - dy * 2))
    }
}

// MARK: - Multi-Display Screen Capture Studio Sheet

struct ScreenCaptureStudioSheet: View {
    let backupRoot: URL
    let onCaptured: ([URL]) -> Void
    @Environment(\.dismiss) private var dismiss

    @ViewState private var displays: [ConnectedMacDisplay] = []
    @ViewState private var selectedDisplayID: UInt32 = 0
    @ViewState private var previewCGImage: CGImage? = nil
    @ViewState private var isLoadingPreview: Bool = false
    @ViewState private var previewPermissionNeeded: Bool = false
    @ViewState private var hideAppDuringCrosshair: Bool = true
    @ViewState private var cropNormalized: CGRect? = nil
    @ViewState private var dragStart: CGPoint? = nil
    @ViewState private var liveDragNormalized: CGRect? = nil
    @ViewState private var statusMessage: String? = nil

    private var activeDisplay: ConnectedMacDisplay? {
        displays.first(where: { $0.displayID == selectedDisplayID }) ?? displays.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header + Fast Crosshair Actions
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Capture Any Portion of Your Mac Displays")
                        .font(.title3.bold())
                    Text("Drag a selection across any monitor with the system crosshair, snap a window, or select a display region right below.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Hide app while selecting", isOn: $hideAppDuringCrosshair)
                    .toggleStyle(.checkbox)
                    .font(.caption)
            }

            // One-Click Native Capture Strip
            HStack(spacing: 10) {
                Button {
                    runSystemCrosshair(mode: .portionCrosshair)
                } label: {
                    Label("Select Portion on Screen (Crosshair)", systemImage: "viewfinder.rectangular")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)

                Button {
                    runSystemCrosshair(mode: .singleWindow)
                } label: {
                    Label("Snap Single Window", systemImage: "macwindow")
                }
                .buttonStyle(.bordered)

                if MacScreenCaptureService.clipboardContainsImage() {
                    Button {
                        if let saved = MacScreenCaptureService.saveClipboardImage(under: backupRoot) {
                            onCaptured([saved])
                            dismiss()
                        }
                    } label: {
                        Label("Use Clipboard Image", systemImage: "doc.on.clipboard")
                    }
                    .buttonStyle(.bordered)
                }

                Spacer()
            }

            Divider()

            // Multi-Display Selector Bar + Refresh Preview
            HStack(spacing: 8) {
                Text("Display Preview:")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                ForEach(displays) { disp in
                    Button {
                        selectedDisplayID = disp.displayID
                        cropNormalized = nil
                        Task { await refreshDisplayPreview() }
                    } label: {
                        Label(disp.menuTitle, systemImage: "display")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .tint(disp.displayID == activeDisplay?.displayID ? .accentColor : nil)
                    .controlSize(.small)
                }

                Spacer()

                if cropNormalized != nil {
                    Button("Clear Selection Box") {
                        cropNormalized = nil
                    }
                    .controlSize(.small)
                }

                Button {
                    Task { await refreshDisplayPreview() }
                } label: {
                    Label("Refresh Preview", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
            }

            // Interactive Display Region Selection Canvas
            GeometryReader { geo in
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.black.opacity(0.86))

                    if isLoadingPreview {
                        ProgressView("Capturing live display preview…")
                            .foregroundStyle(.white)
                    } else if let cg = previewCGImage {
                        let fitted = fitRect(width: CGFloat(cg.width), height: CGFloat(cg.height), in: geo.size.insetBy(dx: 12, dy: 12))
                        Image(decorative: cg, scale: 1.0)
                            .resizable()
                            .frame(width: fitted.width, height: fitted.height)
                            .position(x: fitted.midX, y: fitted.midY)

                        if let sel = liveDragNormalized ?? cropNormalized {
                            let r = CGRect(
                                x: fitted.minX + sel.origin.x * fitted.width,
                                y: fitted.minY + sel.origin.y * fitted.height,
                                width: sel.size.width * fitted.width,
                                height: sel.size.height * fitted.height
                            )
                            Rectangle()
                                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [6, 3]))
                                .background(Color.accentColor.opacity(0.14))
                                .frame(width: r.width, height: r.height)
                                .position(x: r.midX, y: r.midY)
                        }

                        Color.clear
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 4)
                                    .onChanged { val in
                                        let s = dragStart ?? val.startLocation
                                        dragStart = s
                                        liveDragNormalized = normalize(s, val.location, in: fitted)
                                    }
                                    .onEnded { val in
                                        if let s = dragStart,
                                           let n = normalize(s, val.location, in: fitted),
                                           n.width > 0.01, n.height > 0.01 {
                                            cropNormalized = n
                                        }
                                        dragStart = nil
                                        liveDragNormalized = nil
                                    }
                            )
                    } else if previewPermissionNeeded {
                        VStack(spacing: 10) {
                            Image(systemName: "rectangle.dashed.badge.record")
                                .font(.system(size: 34))
                                .foregroundStyle(.white.opacity(0.85))
                            Text("Click \"Select Portion on Screen (Crosshair)\" above to capture immediately")
                                .font(.headline)
                                .foregroundStyle(.white)
                            Text("To also show live full-display previews inside this window, allow Screen Recording in System Settings.")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.75))
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 440)
                            Button("Open Screen Recording Settings") {
                                MacScreenCaptureService.openScreenRecordingPrivacySettings()
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding()
                    }
                }
            }
            .frame(minHeight: 340)

            if let msg = statusMessage {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Text(cropNormalized == nil
                     ? "Tip: Drag anywhere on the display preview above to crop a specific region, or use the whole display."
                     : "Selected portion ready — click \"Use Selected Portion\" below.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)

                if previewCGImage != nil {
                    Button(cropNormalized == nil ? "Use Full Display" : "Use Selected Portion") {
                        saveFromPreviewAndClose()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(18)
        .frame(width: 820, height: 590)
        .task {
            displays = MacScreenCaptureService.connectedDisplays()
            selectedDisplayID = displays.first?.displayID ?? 0
            await refreshDisplayPreview()
        }
    }

    private func runSystemCrosshair(mode: ScreenInteractiveMode) {
        let hide = hideAppDuringCrosshair
        let root = backupRoot
        let cb = onCaptured
        dismiss()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 140_000_000)
            if let url = try? await MacScreenCaptureService.captureInteractively(
                mode: mode,
                hideAppWhileSelecting: hide,
                backupRoot: root
            ) {
                cb([url])
            }
        }
    }

    private func refreshDisplayPreview() async {
        guard let disp = activeDisplay else { return }
        isLoadingPreview = true
        previewPermissionNeeded = false
        defer { isLoadingPreview = false }
        do {
            let cg = try await MacScreenCaptureService.captureDisplayCGImageViaSCK(
                displayID: disp.displayID,
                excludeOwnApp: true
            )
            previewCGImage = cg
        } catch {
            previewCGImage = nil
            previewPermissionNeeded = true
        }
    }

    private func saveFromPreviewAndClose() {
        guard let cg = previewCGImage else { return }
        do {
            let finalCG = try ImageRegionEditor.applyEdits(
                to: cg,
                cropNormalizedTopLeft: cropNormalized
            )
            let prefix = cropNormalized == nil
                ? "Display - \(activeDisplay?.name ?? "Mac")"
                : "Screen Region - \(activeDisplay?.name ?? "Mac")"
            let saved = try VaultCaptureStore.savePNG(finalCG, prefix: prefix, under: backupRoot)
            onCaptured([saved])
            dismiss()
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    private func fitRect(width: CGFloat, height: CGFloat, in bounds: CGRect) -> CGRect {
        guard width > 0, height > 0 else { return bounds }
        let s = min(bounds.width / width, bounds.height / height)
        let w = width * s
        let h = height * s
        return CGRect(x: bounds.minX + (bounds.width - w) / 2, y: bounds.minY + (bounds.height - h) / 2, width: w, height: h)
    }

    private func normalize(_ a: CGPoint, _ b: CGPoint, in rect: CGRect) -> CGRect? {
        guard rect.width > 1, rect.height > 1 else { return nil }
        let x1 = max(0, min(1, (a.x - rect.minX) / rect.width))
        let y1 = max(0, min(1, (a.y - rect.minY) / rect.height))
        let x2 = max(0, min(1, (b.x - rect.minX) / rect.width))
        let y2 = max(0, min(1, (b.y - rect.minY) / rect.height))
        return CGRect(x: min(x1, x2), y: min(y1, y2), width: abs(x2 - x1), height: abs(y2 - y1))
    }
}

// MARK: - Live Multi-Camera Capture Studio Sheet (Built-in, Continuity iPhone/iPad, Desk View, USB)

struct CameraCaptureSheet: View {
    let backupRoot: URL
    let onUsePhotos: ([URL]) -> Void
    @Environment(\.dismiss) private var dismiss

    @ViewState private var camera = MacCameraController()
    @ViewState private var editingPhotoIndex: Int? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header & Multi-Camera Picker
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Capture Photo From Any Camera")
                        .font(.title3.bold())
                    Text("Works with your built-in Mac camera, iPhone/iPad Continuity Camera, Desk View, and external USB cameras.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if !camera.availableCameras.isEmpty {
                    Picker("Camera", selection: Binding(
                        get: { camera.selectedCameraID },
                        set: { newID in camera.switchToCamera(id: newID) }
                    )) {
                        ForEach(camera.availableCameras) { dev in
                            Label(dev.displayLabel, systemImage: dev.symbolName)
                                .tag(dev.id)
                        }
                    }
                    .frame(maxWidth: 320)
                }

                Button {
                    camera.refreshCameras()
                    if !camera.selectedCameraID.isEmpty {
                        camera.switchToCamera(id: camera.selectedCameraID)
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Rescan connected USB & Continuity cameras")
            }

            // Live Viewfinder Area
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.black)

                if camera.permissionState == .denied {
                    VStack(spacing: 12) {
                        Image(systemName: "video.slash.fill")
                            .font(.system(size: 38))
                            .foregroundStyle(.orange)
                        Text("Camera Access Is Off for Z.ai Chat Vault")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text("Switch on Camera access in System Settings → Privacy & Security → Camera to snap photos directly into your queries.")
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.75))
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 440)
                        Button("Open Camera Privacy Settings") {
                            MacCameraController.openCameraPrivacySettings()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(24)
                } else if camera.availableCameras.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "web.camera")
                            .font(.system(size: 36))
                            .foregroundStyle(.white.opacity(0.8))
                        Text("No Camera Detected")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text("Connect any USB webcam, open your MacBook lid, or bring your unlocked iPhone nearby for Continuity Camera.")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.72))
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 430)
                    }
                    .padding(24)
                } else {
                    CameraLivePreviewView(session: camera.session, isMirrored: camera.mirrorPreview)
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                    if camera.countdownRemaining > 0 {
                        Text("\(camera.countdownRemaining)")
                            .font(.system(size: 76, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(28)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }
            }
            .frame(minHeight: 340)

            // Shutter Controls & Mirror Options
            HStack(spacing: 12) {
                Toggle("Mirror preview", isOn: Binding(
                    get: { camera.mirrorPreview },
                    set: { camera.mirrorPreview = $0 }
                ))
                .toggleStyle(.checkbox)
                .font(.caption)

                Toggle("Keep saved photo mirrored", isOn: Binding(
                    get: { camera.keepSavedPhotoMirrored },
                    set: { camera.keepSavedPhotoMirrored = $0 }
                ))
                .toggleStyle(.checkbox)
                .font(.caption)
                .help("Leave off so printed text, notes, and labels held up to your camera stay right-way-round for AI reading.")

                Spacer()

                Button {
                    Task { await camera.snapPhoto(delaySeconds: 3, backupRoot: backupRoot) }
                } label: {
                    Label("3s Timer", systemImage: "timer")
                }
                .buttonStyle(.bordered)
                .disabled(camera.isCapturingPhoto || camera.permissionState != .authorized || camera.availableCameras.isEmpty)
                .help("3-second countdown — handy when holding up a document, sketch, or device with both hands")

                Button {
                    Task { await camera.snapPhoto(delaySeconds: 0, backupRoot: backupRoot) }
                } label: {
                    Label(camera.capturedURLs.isEmpty ? "Take Photo" : "Take Another", systemImage: "camera.shutter.button.fill")
                        .font(.headline)
                        .padding(.horizontal, 8)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.space, modifiers: [])
                .disabled(camera.isCapturingPhoto || camera.permissionState != .authorized || camera.availableCameras.isEmpty)
            }

            if let err = camera.statusError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            // Multi-Shot Filmstrip (With 1-Click Crop / Highlight!)
            if !camera.capturedURLs.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(Array(camera.capturedURLs.enumerated()), id: \.element.path) { idx, url in
                            CapturedShotThumbnailCard(
                                url: url,
                                onCropEdit: { editingPhotoIndex = idx },
                                onDelete: {
                                    camera.capturedURLs.removeAll { $0 == url }
                                }
                            )
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            Divider()

            // Footer Actions
            HStack {
                Text("Photos are saved locally in your Mac Vault and read with Vision OCR + multimodal AI.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") {
                    camera.stopPreview()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                if camera.capturedURLs.isEmpty {
                    Button("Snap & Use Now") {
                        Task {
                            await camera.snapPhoto(delaySeconds: 0, backupRoot: backupRoot)
                            if !camera.capturedURLs.isEmpty {
                                let urls = camera.capturedURLs
                                camera.stopPreview()
                                onUsePhotos(urls)
                                dismiss()
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(camera.isCapturingPhoto || camera.permissionState != .authorized || camera.availableCameras.isEmpty)
                } else {
                    Button("Use \(camera.capturedURLs.count) Photo\(camera.capturedURLs.count == 1 ? "" : "s") in Query") {
                        let urls = camera.capturedURLs
                        camera.stopPreview()
                        onUsePhotos(urls)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(18)
        .frame(width: 780, height: 610)
        .task {
            await camera.startObservingAndPreview()
        }
        .onDisappear {
            camera.stopPreview()
        }
        .sheet(isPresented: Binding(
            get: { editingPhotoIndex != nil },
            set: { if !$0 { editingPhotoIndex = nil } }
        )) {
            if let idx = editingPhotoIndex, idx < camera.capturedURLs.count {
                ImageCropAndMarkupSheet(
                    sourceURL: camera.capturedURLs[idx],
                    backupRoot: backupRoot
                ) { editedURL in
                    if idx < camera.capturedURLs.count {
                        camera.capturedURLs[idx] = editedURL
                    }
                }
            }
        }
    }
}

private struct CapturedShotThumbnailCard: View {
    let url: URL
    let onCropEdit: () -> Void
    let onDelete: () -> Void
    @ViewState private var thumb: NSImage? = nil

    var body: some View {
        VStack(spacing: 4) {
            ZStack(alignment: .topTrailing) {
                if let thumb {
                    Image(nsImage: thumb)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 108, height: 74)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.primary.opacity(0.08))
                        .frame(width: 108, height: 74)
                }

                Button(action: onDelete) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.white, .black.opacity(0.65))
                }
                .buttonStyle(.plain)
                .padding(4)
            }

            Button("Crop / Highlight", action: onCropEdit)
                .font(.caption2)
                .controlSize(.mini)
                .buttonStyle(.bordered)
        }
        .task(id: url) {
            thumb = await AsyncThumbnailCache.shared.thumbnail(for: url, maxPixelSize: 280)
        }
    }
}
