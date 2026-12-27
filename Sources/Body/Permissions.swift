import ApplicationServices
import CoreGraphics

/// 三项权限里和身体有关的两项。
public enum Permissions {
    /// 辅助功能：能动键鼠，也能听用户的手。
    public static var canControl: Bool { AXIsProcessTrusted() }

    /// 弹出系统的授权提示。已经给过就什么都不发生。
    @discardableResult
    public static func askForControl() -> Bool {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    public static var canSeeScreen: Bool { CGPreflightScreenCaptureAccess() }

    @discardableResult
    public static func askForScreen() -> Bool { CGRequestScreenCaptureAccess() }
}
