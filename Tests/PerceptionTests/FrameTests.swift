import CoreGraphics
import XCTest
@testable import LimberCore
@testable import LimberPerception

final class FrameTests: XCTestCase {
    func testArchiveCapsBytesAndPrunesOldFrames() throws {
        let full = try image(width: 8, height: 8, shade: 0.4)
        let half = try XCTUnwrap(FrameImage.half(full))
        let cost = half.bytesPerRow * half.height
        var ring = FrameArchive(duration: 4, byteLimit: cost * 2)
        ring.append(full: full, half: half, at: 1, changed: 1)
        ring.append(full: full, half: half, at: 1.1, changed: 0.1)
        ring.append(full: full, half: half, at: 1.2, changed: 0.1)
        XCTAssertLessThanOrEqual(ring.byteCount, cost * 2)
        XCTAssertEqual(ring.entries.map(\.time), [1.1, 1.2])

        ring.age(to: 6)
        XCTAssertLessThanOrEqual(ring.byteCount, cost * 2)
        XCTAssertTrue(ring.entries.allSatisfy { $0.time >= 2 })
    }

    func testLongStillnessKeepsActionBeforeFrameWithoutInventingChange() throws {
        let old = try image(width: 12, height: 8, shade: 0.2)
        let new = try image(width: 12, height: 8, shade: 0.8)
        let oldHalf = try XCTUnwrap(FrameImage.half(old))
        let newHalf = try XCTUnwrap(FrameImage.half(new))
        var ring = FrameArchive()
        ring.append(full: old, half: oldHalf, at: 0, changed: 1)
        ring.age(to: 20)
        XCTAssertEqual(ring.entries.count, 1)
        XCTAssertEqual(ring.entries[0].time, 16, accuracy: 0.0001)
        XCTAssertEqual(ring.entries[0].changed, 0)
        XCTAssertFalse(ring.changed(onOrAfter: 16, threshold: 0.002))

        ring.append(full: new, half: newHalf, at: 20, changed: 0.25)
        let timeline = ring.timeline(start: 19.8, end: 20)
        XCTAssertGreaterThanOrEqual(timeline.first?.time ?? 0, 19.7)
        XCTAssertLessThan(timeline.first?.time ?? 20, 19.8)
        XCTAssertTrue(timeline.first?.image === oldHalf)
        XCTAssertTrue(timeline.last?.image === newHalf)
    }

    func testTimelineNeverBackdatesFirstFutureFrameAndStaysBounded() throws {
        let full = try image(width: 6, height: 6, shade: 0.5)
        let half = try XCTUnwrap(FrameImage.half(full))
        var ring = FrameArchive()
        ring.append(full: full, half: half, at: 6, changed: 1)
        ring.append(full: full, half: half, at: 7, changed: 0)

        let shortTimeline = ring.timeline(start: 5, end: 7)
        XCTAssertEqual(shortTimeline.first?.time, 6)
        let longTimeline = ring.timeline(start: 5, end: 10_000)
        XCTAssertLessThanOrEqual(longTimeline.count, 61)
    }

    func testActionMosaicKeepsStrictPreviousPressNearestAndFinalStableFrame() throws {
        var ring = FrameArchive()
        var halves: [Double: CGImage] = [:]
        let times = [9.90, 9.95, 10.00] + stride(from: 10.05, through: 10.80, by: 0.05).map { $0 }
        for (index, time) in times.enumerated() {
            let full = try image(width: 120, height: 80,
                                 red: CGFloat(index % 3) / 2,
                                 green: CGFloat((index / 3) % 3) / 2,
                                 blue: CGFloat((index / 9) % 3) / 2)
            let half = try XCTUnwrap(FrameImage.half(full))
            halves[time] = half
            ring.append(full: full, half: half, at: time, changed: 1)
        }

        var report = BodyReport()
        report.startedAt = 10.0
        report.endedAt = 10.75
        let press = 10.51
        report.presses = [PathPoint(time: press, position: Vec(30, 40))]
        let screen = Box(0, 0, 120, 80)
        let now = 11.20
        let mosaic = try XCTUnwrap(ring.mosaic(for: report, through: now, screen: screen))

        XCTAssertGreaterThan(mosaic.times.count, 9)
        XCTAssertEqual(mosaic.plan.cells.count, 9)
        XCTAssertLessThan(mosaic.times[0], report.startedAt)
        let previous = try XCTUnwrap(halves[9.95])
        XCTAssertTrue(mosaic.frames[mosaic.plan.cells[0].frame] === previous)
        XCTAssertFalse(mosaic.frames[mosaic.plan.cells[0].frame] === halves[10.0])

        let nearestPress = try XCTUnwrap(mosaic.times.indices.min {
            abs(mosaic.times[$0] - press) < abs(mosaic.times[$1] - press)
        })
        XCTAssertTrue(mosaic.plan.cells.contains { $0.frame == nearestPress })
        XCTAssertEqual(mosaic.plan.cells.last?.frame, mosaic.times.count - 1)
        XCTAssertEqual(mosaic.times.last, now)
        XCTAssertTrue(mosaic.frames[mosaic.plan.cells.last!.frame] === halves[10.80])

        for cell in mosaic.plan.cells {
            XCTAssertEqual(cell.box.w, screen.w / 2)
            XCTAssertEqual(cell.box.h, screen.h / 2)
            XCTAssertEqual(mosaic.frames[cell.frame].width, 60)
            XCTAssertEqual(mosaic.frames[cell.frame].height, 40)
        }
    }

    func testActionMosaicFillsStillnessWithLastCapturedImage() throws {
        let full = try image(width: 120, height: 80, red: 0.9, green: 0.1, blue: 0.3)
        let half = try XCTUnwrap(FrameImage.half(full))
        var ring = FrameArchive()
        ring.append(full: full, half: half, at: 1, changed: 1)
        ring.age(to: 6)

        var report = BodyReport()
        report.startedAt = 5.9
        report.endedAt = 6
        let mosaic = try XCTUnwrap(ring.mosaic(for: report, through: 6.2, screen: Box(0, 0, 120, 80)))

        XCTAssertGreaterThan(mosaic.frames.count, 1)
        XCTAssertEqual(mosaic.times.last, 6.2)
        XCTAssertTrue(mosaic.frames.allSatisfy { $0 === half })
        XCTAssertTrue(mosaic.plan.cells.allSatisfy { mosaic.frames[$0.frame] === half })
    }

    func testActionMosaicKeepsMillisecondRoundingBoundary() throws {
        let full = try image(width: 12, height: 8, shade: 0.5)
        let half = try XCTUnwrap(FrameImage.half(full))
        var ring = FrameArchive()
        ring.append(full: full, half: half, at: 0, changed: 1)
        ring.append(full: full, half: half, at: 1, changed: 0)

        var roundedReport = BodyReport()
        roundedReport.startedAt = 0
        roundedReport.endedAt = 1.0005
        let rounded = try XCTUnwrap(ring.mosaic(for: roundedReport, through: 1.0005,
                                               screen: Box(0, 0, 12, 8)))
        var appendedReport = BodyReport()
        appendedReport.startedAt = 0
        appendedReport.endedAt = 1.0015
        let appended = try XCTUnwrap(ring.mosaic(for: appendedReport, through: 1.0015,
                                                screen: Box(0, 0, 12, 8)))

        XCTAssertEqual(rounded.times.count + 1, appended.times.count)
        XCTAssertEqual(rounded.times.last, 1.0005)
        XCTAssertEqual(appended.times.last, 1.0015)
    }

    func testScreenSpaceMapsPointsAndPixelsBothWays() throws {
        let screen = Box(100, 50, 200, 100)
        let pixels = try XCTUnwrap(ScreenSpace.pixels(for: Box(150, 75, 20, 10), on: screen,
                                                      width: 400, height: 200))
        XCTAssertEqual(pixels, CGRect(x: 100, y: 50, width: 40, height: 20))
        let points = try XCTUnwrap(ScreenSpace.points(from: pixels, on: screen, width: 400, height: 200))
        XCTAssertEqual(points, Box(150, 75, 20, 10))
    }

    private func image(width: Int, height: Int, shade: CGFloat) throws -> CGImage {
        try image(width: width, height: height, red: shade, green: shade, blue: shade)
    }

    private func image(width: Int, height: Int, red: CGFloat, green: CGFloat, blue: CGFloat) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }
}
