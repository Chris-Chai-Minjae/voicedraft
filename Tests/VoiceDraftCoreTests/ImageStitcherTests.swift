import CoreGraphics
import Foundation
import Testing
@testable import VoiceDraftCore

private func pattern(width: Int = 48, height: Int, offset: Int = 0, seed: Int = 7) throws -> CGImage {
    var pixels = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let index = (y * width + x) * 4
            var value = UInt32(truncatingIfNeeded: (y + offset) * 7919 + x * 104729 + seed * 31)
            value ^= value << 13; value ^= value >> 17; value ^= value << 5
            pixels[index] = UInt8(truncatingIfNeeded: value)
            pixels[index + 1] = UInt8(truncatingIfNeeded: value >> 8)
            pixels[index + 2] = UInt8(truncatingIfNeeded: value >> 16)
        }
    }
    let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
    return try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                               bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
}

private func renderedBytes(_ image: CGImage) throws -> Data {
    var bytes = Data(count: image.width * image.height * 4)
    try bytes.withUnsafeMutableBytes { buffer in
        let context = try #require(CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                                            bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    return bytes
}

@Test(arguments: [48, 640]) func scrollingStitchesExactPixelsAndTopBottomOrientation(width: Int) throws {
    let a = try pattern(width: width, height: 100), b = try pattern(width: width, height: 100, offset: 55)
    let c = try pattern(width: width, height: 100, offset: 110)
    #expect(try ImageStitcher.overlap(previous: a, next: b) == 45)
    let result = try ImageStitcher.stitch([a, b, c])
    #expect(result.width == width); #expect(result.height == 210)
    #expect(try renderedBytes(result) == renderedBytes(pattern(width: width, height: 210)))
}

@Test func smallPixelNoiseStillFindsTheScrollOverlap() throws {
    let a = try pattern(height: 100), b = try pattern(height: 100, offset: 55)
    let original = try #require(b.dataProvider?.data) as Data
    var pixels = [UInt8](original)
    for index in pixels.indices where index % 4 != 3 { pixels[index] = min(254, pixels[index]) + 1 }
    let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
    let noisy = try #require(CGImage(width: 48, height: 100, bitsPerComponent: 8, bitsPerPixel: 32,
                                    bytesPerRow: 48 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    #expect(try ImageStitcher.overlap(previous: a, next: noisy) == 45)
}

@Test func unchangedBottomFrameAddsNoDuplicateRows() throws {
    let frame = try pattern(height: 80)
    #expect(try ImageStitcher.overlap(previous: frame, next: frame) == 80)
    #expect(try renderedBytes(ImageStitcher.stitch([frame, frame])) == renderedBytes(frame))
}

@Test func singleFramePreservesPixels() throws {
    let frame = try pattern(height: 64)
    #expect(try renderedBytes(ImageStitcher.stitch([frame])) == renderedBytes(frame))
}

@Test func unrelatedAndReverseScrollFramesFailExplicitly() throws {
    let frame = try pattern(height: 80)
    #expect(throws: ImageStitcher.StitchError.self) {
        try ImageStitcher.stitch([frame, pattern(height: 80, seed: 100)])
    }
    #expect(throws: ImageStitcher.StitchError.self) {
        try ImageStitcher.stitch([pattern(height: 80, offset: 30), frame])
    }
}

@Test func frameCountAndDimensionsAreBounded() throws {
    let frame = try pattern(height: 40)
    #expect(throws: ImageStitcher.StitchError.self) { try ImageStitcher.stitch([]) }
    #expect(throws: ImageStitcher.StitchError.self) { try ImageStitcher.stitch(Array(repeating: frame, count: 9)) }
    #expect(throws: ImageStitcher.StitchError.self) { try ImageStitcher.stitch([frame, pattern(width: 49, height: 40)]) }
    #expect(throws: ImageStitcher.StitchError.self) { try ImageStitcher.stitch([frame, pattern(height: 41)]) }
}

@Test func cumulativeInputPixelLimitIsEnforcedBeforeStitchAllocation() throws {
    // Repeated CGImage references keep the fixture small while exercising aggregate memory bounds.
    let image = try pattern(width: 2048, height: 2048)
    #expect(throws: ImageStitcher.StitchError.self) { try ImageStitcher.stitch(Array(repeating: image, count: 8)) }
}

@Test(arguments: [1, 2]) func cancelledStitchDoesNotProduceAnImage(count: Int) async throws {
    let frame = try pattern(height: 80)
    let job = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try ImageStitcher.stitch(Array(repeating: frame, count: count))
    }
    do {
        _ = try await job.value
        Issue.record("Cancelled stitching returned an image")
    } catch is CancellationError { }
}

@Test func repeatedTextureDoesNotInventAJoin() throws {
    let a = try pattern(height: 120)
    let strip = try #require(a.cropping(to: CGRect(x: 0, y: 0, width: 48, height: 20)))
    let context = try #require(CGContext(data: nil, width: 48, height: 120, bitsPerComponent: 8,
                                        bytesPerRow: 48 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    for row in stride(from: 0, to: 120, by: 20) { context.draw(strip, in: CGRect(x: 0, y: row, width: 48, height: 20)) }
    let repeated = try #require(context.makeImage())
    let shiftedContext = try #require(CGContext(data: nil, width: 48, height: 120, bitsPerComponent: 8,
                                               bytesPerRow: 48 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    for row in stride(from: -10, to: 120, by: 20) {
        shiftedContext.draw(strip, in: CGRect(x: 0, y: row, width: 48, height: 20))
    }
    let shifted = try #require(shiftedContext.makeImage())
    #expect(throws: ImageStitcher.StitchError.self) { try ImageStitcher.overlap(previous: repeated, next: shifted) }
}
