import AppKit
import CoreGraphics
import Foundation
import LimberCore

extension ScreenSpace {
    /// 身体坐标从主屏左上角起；AppKit 全局坐标从左下角起。
    static func appKitPoint(_ point: Vec, main: Box, cocoaFrame: CGRect) -> CGPoint {
        CGPoint(x: cocoaFrame.minX + point.x - main.x,
                y: cocoaFrame.maxY - (point.y - main.y))
    }
}

struct WindowHitResult: Sendable {
    let windowNumber: Int?
    let application: FrontApp?
}

/// 先让 WindowServer 选中窗口，再把窗口号映射回进程。
final class WindowHit: @unchecked Sendable {
    typealias WindowAtPoint = @Sendable (CGPoint) async -> WindowHitResult?
    typealias ApplicationForWindow = @Sendable (Int) async -> FrontApp?
    typealias Screen = @Sendable () -> Box
    typealias CocoaFrame = @Sendable () async -> CGRect?

    private let windowAtPoint: WindowAtPoint
    private let applicationForWindow: ApplicationForWindow
    private let screen: Screen
    private let cocoaFrame: CocoaFrame

    init() {
        windowAtPoint = { point in
            await MainActor.run {
                var below: Int = 0
                for _ in 0..<8 {
                    let number = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: below)
                    guard number > 0 else { return nil }
                    if let own = NSApp?.windows.first(where: { $0.windowNumber == number }) {
                        if own.ignoresMouseEvents {
                            below = number
                            continue
                        }
                        let info = Bundle.main.localizedInfoDictionary ?? Bundle.main.infoDictionary ?? [:]
                        let name = info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String ?? "顺手"
                        return WindowHitResult(windowNumber: nil,
                                               application: FrontApp(name: name, bundleID: Bundle.main.bundleIdentifier ?? "", pid: getpid()))
                    }
                    return WindowHitResult(windowNumber: number, application: nil)
                }
                return nil
            }
        }
        applicationForWindow = { number in await Self.application(windowNumber: number) }
        screen = { ScreenSpace.main }
        cocoaFrame = { await MainActor.run { NSScreen.screens.first?.frame } }
    }

    /// 注入假的窗口服务器和屏幕，测试不会触碰真实桌面。
    init(screen: @escaping Screen, windowAtPoint: @escaping WindowAtPoint,
         applicationForWindow: @escaping ApplicationForWindow, cocoaFrame: @escaping CocoaFrame) {
        self.screen = screen
        self.windowAtPoint = windowAtPoint
        self.applicationForWindow = applicationForWindow
        self.cocoaFrame = cocoaFrame
    }

    func hit(_ point: Vec) async -> FrontApp? {
        let main = screen()
        guard point.isFinite, main.contains(point), let frame = await cocoaFrame(),
              let result = await windowAtPoint(ScreenSpace.appKitPoint(point, main: main, cocoaFrame: frame)) else { return nil }
        if let application = result.application { return application }
        guard let number = result.windowNumber, number > 0 else { return nil }
        return await applicationForWindow(number)
    }

    private static func application(windowNumber: Int) async -> FrontApp? {
        let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(windowNumber)) as? [[String: Any]] ?? []
        guard let info = windows.first(where: { ($0[kCGWindowNumber as String] as? Int) == windowNumber }),
              let rawPID = info[kCGWindowOwnerPID as String] as? NSNumber else { return nil }
        let pid = rawPID.int32Value
        guard pid > 0 else { return nil }
        let fallbackName = info[kCGWindowOwnerName as String] as? String ?? ""
        let bundleID = await MainActor.run { NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "" }
        return FrontApp(name: fallbackName, bundleID: bundleID, pid: pid)
    }
}
