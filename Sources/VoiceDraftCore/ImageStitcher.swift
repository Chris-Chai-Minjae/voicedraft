import Foundation
import CoreGraphics

/// Downward scrolling only. Ambiguous/unrelated frames fail instead of inventing a join.
public enum ImageStitcher {
    public static let maximumFrames = 8
    public static let maximumPixels = 32_000_000

    public enum StitchError: LocalizedError {
        case invalidFrames, sizeLimit, noOverlap, imageConversion
        public var errorDescription: String? {
            switch self {
            case .invalidFrames: "같은 너비의 화면을 1~8장 선택해 주세요."
            case .sizeLimit: "캡처 이미지가 메모리 한도를 초과했습니다. 영역이나 프레임 수를 줄여 주세요."
            case .noOverlap: "화면 사이의 겹치는 부분을 확인할 수 없습니다. 고정된 머리글을 제외하고 더 작은 영역으로 다시 시도해 주세요."
            case .imageConversion: "이미지를 변환하지 못했습니다."
            }
        }
    }

    public static func stitch(_ frames: [CGImage]) throws -> CGImage {
        try Task.checkCancellation()
        guard let first = frames.first, frames.count <= maximumFrames,
              first.width > 0, first.height > 0, first.width <= 16_384, first.height <= 16_384,
              frames.allSatisfy({ $0.width == first.width && $0.height == first.height }) else {
            throw StitchError.invalidFrames
        }
        let inputPixels = frames.reduce(Int64(0)) { $0 + Int64($1.width) * Int64($1.height) }
        guard inputPixels <= maximumPixels else { throw StitchError.sizeLimit }
        var joins: [Int] = [0]
        for index in 1..<frames.count {
            try Task.checkCancellation()
            joins.append(try overlap(previous: frames[index - 1], next: frames[index]))
        }
        let height = zip(frames, joins).reduce(0) { $0 + $1.0.height - $1.1 }
        guard first.width <= maximumPixels / max(1, height) else { throw StitchError.sizeLimit }
        guard let context = CGContext(data: nil, width: first.width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: first.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw StitchError.imageConversion
        }
        var top = 0
        for (frame, overlap) in zip(frames, joins) {
            let remaining = frame.height - overlap
            guard remaining > 0 else { continue }
            guard let crop = frame.cropping(to: CGRect(x: 0, y: overlap, width: frame.width, height: remaining)) else {
                throw StitchError.imageConversion
            }
            context.draw(crop, in: CGRect(x: 0, y: height - top - remaining, width: frame.width, height: remaining))
            top += remaining
        }
        guard let result = context.makeImage() else { throw StitchError.imageConversion }
        return result
    }

    public static func overlap(previous: CGImage, next: CGImage) throws -> Int {
        try Task.checkCancellation()
        guard previous.width == next.width, previous.height == next.height, previous.height >= 16,
              previous.width <= 16_384, previous.height <= 16_384 else {
            throw StitchError.invalidFrames
        }
        guard previous.width <= maximumPixels / previous.height else { throw StitchError.sizeLimit }
        let width = min(96, previous.width), height = previous.height
        let a = try samples(previous, width: width), b = try samples(next, width: width)
        func difference(_ overlap: Int) -> Double {
            let step = max(1, overlap / 80)
            var total = 0, count = 0
            for row in stride(from: 0, to: overlap, by: step) {
                for column in 0..<width {
                    let left = ((height - overlap + row) * width + column) * 4
                    let right = (row * width + column) * 4
                    for channel in 0..<3 {
                        total += abs(Int(a[left + channel]) - Int(b[right + channel])); count += 1
                    }
                }
            }
            return Double(total) / Double(max(1, count))
        }
        if difference(height) <= 0.8 { return height } // End of scrolling; no duplicated frame.
        let minimum = max(8, height / 10), maximum = height - max(4, height / 50)
        guard maximum >= minimum else { throw StitchError.noOverlap }
        var ranked: [(Int, Double)] = []
        for amount in minimum...maximum {
            if amount % 64 == 0 { try Task.checkCancellation() }
            ranked.append((amount, difference(amount)))
        }
        ranked.sort { $0.1 < $1.1 }
        guard let best = ranked.first, best.1 <= 4 else { throw StitchError.noOverlap }
        // Repeated textures can produce multiple equally credible joins.
        if let alternative = ranked.first(where: { abs($0.0 - best.0) > 3 }), alternative.1 < best.1 + 0.7 {
            throw StitchError.noOverlap
        }
        return best.0
    }

    private static func samples(_ image: CGImage, width: Int) throws -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: width * image.height * 4)
        let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: image.height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .low
            // Bitmap row order already matches CGImage's top-origin cropping coordinates.
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: image.height))
            return true
        }
        guard rendered else { throw StitchError.imageConversion }
        return pixels
    }
}
