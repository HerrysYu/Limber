import CoreGraphics
import LimberCore

/// 录屏像素和键鼠点坐标之间的换算。
enum ScreenSpace {
    /// 主屏坐标，单位是点，原点由 Quartz 提供。
    static var main: Box {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        return Box(bounds.origin.x, bounds.origin.y, bounds.width, bounds.height)
    }

    /// 把主屏点坐标换成图像像素，边缘向外取整以免漏掉一条边。
    static func pixels(for points: Box, on screen: Box, width: Int, height: Int) -> CGRect? {
        guard !screen.isEmpty, width > 0, height > 0, let clipped = points.intersection(screen) else { return nil }
        let sx = Double(width) / screen.w, sy = Double(height) / screen.h
        let left = floor((clipped.x - screen.x) * sx)
        let top = floor((clipped.y - screen.y) * sy)
        let right = ceil((clipped.maxX - screen.x) * sx)
        let bottom = ceil((clipped.maxY - screen.y) * sy)
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    /// 把像素矩形换成主屏点坐标。
    static func points(from pixels: CGRect, on screen: Box, width: Int, height: Int) -> Box? {
        guard !screen.isEmpty, width > 0, height > 0 else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let clipped = pixels.intersection(bounds)
        guard !clipped.isNull, !clipped.isEmpty else { return nil }
        let sx = screen.w / Double(width), sy = screen.h / Double(height)
        return Box(screen.x + clipped.minX * sx, screen.y + clipped.minY * sy,
                   clipped.width * sx, clipped.height * sy)
    }
}
