import Foundation
import Accelerate
import CoreGraphics
import CoreMedia
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
@preconcurrency import ScreenCaptureKit

@discardableResult
func runShell(_ path: String, _ args: [String]) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = Pipe()
    do {
        try p.run()
        p.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    } catch {
        return ""
    }
}

func ensureBetterDisplayVirtualScreen() -> CGDirectDisplayID {
    let bd = "/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay"
    guard FileManager.default.fileExists(atPath: bd) else { return 0 }

    let pgrep = runShell("/usr/bin/pgrep", ["-x", "BetterDisplay"])
    if pgrep.isEmpty {
        fputs("[HP66] Launching BetterDisplay...\n", stderr)
        runShell("/usr/bin/open", ["-g", "-a", "BetterDisplay"])
        Thread.sleep(forTimeInterval: 3.0)
    }

    _ = runShell(bd, ["set", "-name=HP Engage 6.6", "-connected=on"])
    let idStr = runShell(bd, ["get", "-name=HP Engage 6.6", "-displayID"])
    if let did = UInt32(idStr), did != 0 {
        return did
    }
    return 0
}

final class FrameStreamer: NSObject, SCStreamOutput, SCStreamDelegate {
    private var usbCtx: OpaquePointer?
    private let rotateDeg: Int32
    private let useRaw: Bool
    private let jpegQuality: Double
    private let usbQueue = DispatchQueue(label: "hp66.usb.send", qos: .userInteractive)
    private let busyLock = NSLock()
    private var isSending = false
    private var frameCount: UInt64 = 0
    private var consecutiveFailures = 0

    private let panelW = 720
    private let panelH = 1440
    private let rotStride = 720 * 4
    private let rotBuf: UnsafeMutableRawPointer
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private let jpegOptions: CFDictionary

    init(usbCtx: OpaquePointer, rotateDeg: Int32, useRaw: Bool, jpegQuality: Double) {
        self.usbCtx = usbCtx
        self.rotateDeg = rotateDeg
        self.useRaw = useRaw
        self.jpegQuality = jpegQuality
        self.rotBuf = UnsafeMutableRawPointer.allocate(byteCount: 720 * 1440 * 4, alignment: 64)
        self.jpegOptions = [
            kCGImageDestinationLossyCompressionQuality: jpegQuality
        ] as CFDictionary
    }

    deinit {
        rotBuf.deallocate()
    }

    private func encodeRotatedJPEG(bgra: UnsafeMutableRawPointer, srcW: Int, srcH: Int, srcStride: Int) -> Data? {
        var srcImg = vImage_Buffer(
            data: bgra,
            height: vImagePixelCount(srcH),
            width: vImagePixelCount(srcW),
            rowBytes: srcStride
        )
        var dstImg = vImage_Buffer(
            data: rotBuf,
            height: vImagePixelCount(panelH),
            width: vImagePixelCount(panelW),
            rowBytes: rotStride
        )

        var backColor: [UInt8] = [0, 0, 0, 255]
        let rotConstant: UInt8 = (rotateDeg == 270) ? 1 : 3
        vImageRotate90_ARGB8888(&srcImg, &dstImg, rotConstant, &backColor, vImage_Flags(kvImageNoFlags))

        guard let provider = CGDataProvider(
            dataInfo: nil,
            data: rotBuf,
            size: panelH * rotStride,
            releaseData: { _, _, _ in }
        ) else { return nil }

        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let cgImage = CGImage(
            width: panelW,
            height: panelH,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: rotStride,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) else { return nil }

        let outData = NSMutableData(capacity: 256 * 1024)!
        guard let dest = CGImageDestinationCreateWithData(outData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, jpegOptions)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return outData as Data
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        busyLock.lock()
        if isSending {
            busyLock.unlock()
            return
        }
        isSending = true
        busyLock.unlock()

        usbQueue.async { [weak self] in
            guard let self = self else { return }
            defer {
                self.busyLock.lock()
                self.isSending = false
                self.busyLock.unlock()
            }

            if self.usbCtx == nil {
                self.usbCtx = t6_open()
                if self.usbCtx == nil {
                    Thread.sleep(forTimeInterval: 1.0)
                    return
                }
                fputs("[HP66] Reconnected USB display!\n", stderr)
            }

            guard let ctx = self.usbCtx else { return }
            let t0 = CFAbsoluteTimeGetCurrent()

            CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

            guard let baseAddr = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)

            let ok: Bool
            var payloadBytes = 0
            let tEncDone: CFAbsoluteTime

            if self.useRaw {
                tEncDone = t0
                payloadBytes = 720 * 1440 * 3
                ok = t6_send_bgra_frame(
                    ctx,
                    baseAddr.assumingMemoryBound(to: UInt8.self),
                    Int32(width),
                    Int32(height),
                    Int32(stride),
                    self.rotateDeg
                )
            } else {
                guard let jpg = self.encodeRotatedJPEG(bgra: baseAddr, srcW: width, srcH: height, srcStride: stride) else {
                    return
                }
                tEncDone = CFAbsoluteTimeGetCurrent()
                payloadBytes = jpg.count
                ok = jpg.withUnsafeBytes { rawBuf in
                    guard let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
                    return t6_send_jpeg_frame(ctx, ptr, rawBuf.count)
                }
            }

            let tDone = CFAbsoluteTimeGetCurrent()

            if ok {
                self.consecutiveFailures = 0
                self.frameCount += 1
                if self.frameCount <= 3 || self.frameCount % 300 == 0 {
                    let encMs = (tEncDone - t0) * 1000.0
                    let usbMs = (tDone - tEncDone) * 1000.0
                    let totalMs = (tDone - t0) * 1000.0
                    let mode = self.useRaw ? "RAW" : "JPEG"
                    let fps = totalMs > 0 ? min(60.0, 1000.0 / totalMs) : 60.0
                    fputs("[HP66] Frame #\(self.frameCount) (\(mode) \(payloadBytes / 1024) KB): enc=\(String(format: "%.1f", encMs))ms usb=\(String(format: "%.1f", usbMs))ms total=\(String(format: "%.1f", totalMs))ms (~\(String(format: "%.0f", fps)) fps max)\n", stderr)
                }
            } else {
                self.consecutiveFailures += 1
                if self.consecutiveFailures >= 3 {
                    fputs("[HP66] USB write failed, reopening device...\n", stderr)
                    t6_close(ctx)
                    self.usbCtx = nil
                    self.consecutiveFailures = 0
                }
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        fputs("[HP66] SCStream stopped with error: \(error). Exiting so LaunchAgent restarts.\n", stderr)
        exit(1)
    }
}

var rotateDeg: Int32 = 90
var requestedDisplayID: CGDirectDisplayID = 0
var touchFlip = false
var useRaw = false
var jpegQuality = 0.88

let args = CommandLine.arguments
if let idx = args.firstIndex(of: "--rotate"), idx + 1 < args.count, let val = Int32(args[idx + 1]) {
    rotateDeg = val
}
if let idx = args.firstIndex(of: "--display-id"), idx + 1 < args.count, let val = UInt32(args[idx + 1]) {
    requestedDisplayID = val
}
if let idx = args.firstIndex(of: "--quality"), idx + 1 < args.count, let val = Double(args[idx + 1]) {
    jpegQuality = min(max(val, 0.3), 0.98)
}
if args.contains("--touch-flip") {
    touchFlip = true
}
if args.contains("--raw") {
    useRaw = true
}

var usbCtx: OpaquePointer? = nil
while usbCtx == nil {
    usbCtx = t6_open()
    if usbCtx == nil {
        fputs("[HP66] Waiting for HP Engage 6.6 USB display (03f0:0182)...\n", stderr)
        Thread.sleep(forTimeInterval: 2.0)
    }
}

let streamer = FrameStreamer(usbCtx: usbCtx!, rotateDeg: rotateDeg, useRaw: useRaw, jpegQuality: jpegQuality)
var activeStream: SCStream?
var touchDriver: TouchDriver?

Task {
    do {
        var target: SCDisplay? = nil
        for attempt in 1...30 {
            if requestedDisplayID == 0 {
                let bdID = ensureBetterDisplayVirtualScreen()
                if bdID != 0 {
                    requestedDisplayID = bdID
                }
            }
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            if requestedDisplayID != 0,
               let match = content.displays.first(where: { $0.displayID == requestedDisplayID }) {
                target = match
                break
            }
            if let match = content.displays.first(where: { $0.width == $0.height * 2 }) {
                target = match
                break
            }
            if content.displays.count == 1, let sole = content.displays.first {
                target = sole
                break
            }
            fputs("[HP66] Waiting for virtual display (attempt \(attempt))...\n", stderr)
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }

        guard let scDisplay = target else {
            fputs("[HP66] Could not find target display. Exiting for restart.\n", stderr)
            exit(1)
        }

        let targetDisplayID = scDisplay.displayID
        fputs("[HP66] Capturing display \(targetDisplayID) (\(scDisplay.width)x\(scDisplay.height)) -> 1440x720 @ 60Hz (\(useRaw ? "RAW" : "HW-JPEG q=\(jpegQuality)"), rotate=\(rotateDeg)°)\n", stderr)

        DispatchQueue.main.async {
            let td = TouchDriver(displayID: targetDisplayID, flip180: touchFlip)
            td.start()
            touchDriver = td
        }

        let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = 1440
        config.height = 720
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = 3
        config.showsCursor = true

        let stream = SCStream(filter: filter, configuration: config, delegate: streamer)
        try stream.addStreamOutput(streamer, type: .screen, sampleHandlerQueue: DispatchQueue(label: "hp66.capture"))
        try await stream.startCapture()
        activeStream = stream
        fputs("[HP66] Live 60Hz display + touch active!\n", stderr)
    } catch {
        fputs("[HP66] Error: \(error)\n", stderr)
        exit(1)
    }
}

signal(SIGINT) { _ in exit(0) }
signal(SIGTERM) { _ in exit(0) }

CFRunLoopRun()
