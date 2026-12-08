import Foundation
import CoreGraphics
import IOKit
import IOKit.hid

final class TouchDriver {
    private var manager: IOHIDManager?
    private var targetDisplayID: CGDirectDisplayID
    private let flip180: Bool
    private var isTouching = false
    private var isTwoFinger = false
    private var lastPt = CGPoint.zero
    private var lastScrollY: Double = 0
    private var lastScrollX: Double = 0
    private var reportBuf = [UInt8](repeating: 0, count: 64)

    init(displayID: CGDirectDisplayID, flip180: Bool = false) {
        self.targetDisplayID = displayID
        self.flip180 = flip180
    }

    func updateDisplayID(_ id: CGDirectDisplayID) {
        self.targetDisplayID = id
    }

    func start() {
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let match: [String: Any] = [
            kIOHIDVendorIDKey as String: 0x03f0,
            kIOHIDProductIDKey as String: 0x0282
        ]
        IOHIDManagerSetDeviceMatching(mgr, match as CFDictionary)

        let ctx = Unmanaged.passUnretained(self).toOpaque()

        IOHIDManagerRegisterDeviceMatchingCallback(mgr, { context, _, _, device in
            guard let context = context else { return }
            let me = Unmanaged<TouchDriver>.fromOpaque(context).takeUnretainedValue()
            me.attachDevice(device)
        }, ctx)

        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let kr = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        if kr == kIOReturnSuccess {
            fputs("[HP66-Touch] HID Manager opened for HP Engage 6.6\" Touch (03f0:0282)\n", stderr)
        } else {
            fputs("[HP66-Touch] IOHIDManagerOpen returned 0x\(String(kr, radix: 16))\n", stderr)
        }
        self.manager = mgr
    }

    private func attachDevice(_ device: IOHIDDevice) {
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        reportBuf.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            IOHIDDeviceRegisterInputReportCallback(
                device,
                base,
                buf.count,
                { context, _, _, _, reportID, report, reportLength in
                    guard let context = context else { return }
                    let me = Unmanaged<TouchDriver>.fromOpaque(context).takeUnretainedValue()
                    me.handleReport(reportID: reportID, data: report, length: reportLength)
                },
                ctx
            )
        }
        fputs("[HP66-Touch] Touchscreen attached and listening!\n", stderr)
    }

    private func handleReport(reportID: UInt32, data: UnsafeMutablePointer<UInt8>, length: CFIndex) {
        // ReportID 5: [id, f1_flags, f1_id, f1_xL, f1_xH, f1_yL, f1_yH, f2_flags, f2_id, f2_xL, f2_xH, f2_yL, f2_yH, count]
        guard reportID == 5, length >= 14 else { return }

        let tip1 = (data[1] & 0x01) != 0
        let rawX1 = Int(data[3]) | (Int(data[4]) << 8)
        let rawY1 = Int(data[5]) | (Int(data[6]) << 8)
        let tip2 = (data[7] & 0x01) != 0
        let count = Int(data[13])

        let bounds = CGDisplayBounds(targetDisplayID)
        guard bounds.width > 0 && bounds.height > 0 else { return }

        var nx = min(max(Double(rawX1) / 1439.0, 0.0), 1.0)
        var ny = min(max(Double(rawY1) / 719.0, 0.0), 1.0)
        if flip180 {
            nx = 1.0 - nx
            ny = 1.0 - ny
        }

        let pt = CGPoint(
            x: bounds.origin.x + nx * bounds.width,
            y: bounds.origin.y + ny * bounds.height
        )

        // Two-finger scroll
        if count >= 2 && tip1 && tip2 {
            if isTouching {
                postMouse(.leftMouseUp, at: lastPt)
                isTouching = false
            }
            if !isTwoFinger {
                isTwoFinger = true
                lastScrollX = pt.x
                lastScrollY = pt.y
            } else {
                let dy = Int32((pt.y - lastScrollY) * 1.5)
                let dx = Int32((pt.x - lastScrollX) * 1.5)
                if dy != 0 || dx != 0 {
                    if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
                        ev.post(tap: .cghidEventTap)
                    }
                    lastScrollX = pt.x
                    lastScrollY = pt.y
                }
            }
            return
        }

        isTwoFinger = false

        if tip1 {
            if !isTouching {
                isTouching = true
                lastPt = pt
                CGWarpMouseCursorPosition(pt)
                postMouse(.leftMouseDown, at: pt)
            } else {
                lastPt = pt
                postMouse(.leftMouseDragged, at: pt)
            }
        } else if isTouching {
            isTouching = false
            postMouse(.leftMouseUp, at: lastPt)
        }
    }

    private func postMouse(_ type: CGEventType, at pt: CGPoint) {
        if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: .left) {
            ev.post(tap: .cghidEventTap)
        }
    }
}
