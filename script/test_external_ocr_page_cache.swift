import Foundation

let source = try String(contentsOfFile: "Features/ExternalOCR/ExternalOCRSession.swift", encoding: .utf8)
let start = source.range(of: "    private func rememberPage")!.lowerBound
let end = source.range(of: "    private func updateObstruction", range: start..<source.endIndex)!.lowerBound
let methods = source[start..<end].replacingOccurrences(of: "private func", with: "func")
precondition(source.contains("recentPages.removeAll()"))
let fingerprintSource = try String(contentsOfFile: "Features/ExternalOCR/ExternalOCRFrameFingerprint.swift", encoding: .utf8)
let fixture = """
import Foundation
import CoreGraphics
enum MangaOCREngineError: Error { case imageUnavailable }
\(fingerprintSource)
struct Result { var regionFailures: [Int]? }
struct Snapshot { let image: CGImage }
final class Validation {
    let snapshot: Snapshot
    let baseline: ExternalOCRFrameFingerprint
    var reference: Result?
    init(_ image: CGImage, failed: Bool = false) {
        baseline = try! ExternalOCRFrameFingerprint(image: image)
        snapshot = Snapshot(image: image); reference = Result(regionFailures: failed ? [1] : [])
    }
}
final class Cache {
    var recentPages: [Validation] = []
\(methods)
}
func image(_ byte: UInt8, width: Int = 8) -> CGImage {
    let data = Data(repeating: byte, count: width * 8)
    return CGImage(width: width, height: 8, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: CGDataProvider(data: data as CFData)!,
        decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
}
let cache = Cache()
let pages = (0..<6).map { Validation(image(UInt8($0))) }
for page in pages.prefix(5) { cache.rememberPage(page) }
precondition(cache.recentPages.count == 5)
precondition(cache.cachedPage(for: image(0)) === pages[0])
cache.rememberPage(pages[0])
cache.rememberPage(pages[5])
precondition(cache.recentPages.count == 5)
precondition(cache.cachedPage(for: image(1)) == nil)
precondition(cache.cachedPage(for: image(0)) === pages[0])
precondition(cache.cachedPage(for: image(7)) == nil)
precondition(cache.cachedPage(for: image(0, width: 7)) == nil)
cache.rememberPage(Validation(image(9), failed: true))
precondition(cache.cachedPage(for: image(9)) == nil)
cache.recentPages.removeAll()
precondition(cache.cachedPage(for: image(0)) == nil)
print("PASS: five-page LRU, exact pixels, dimensions, failed result exclusion and session reset")
"""
let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ocr-cache-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }
let file = directory.appendingPathComponent("main.swift")
try fixture.write(to: file, atomically: true, encoding: .utf8)
let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
process.arguments = ["swift", file.path]
try process.run(); process.waitUntilExit()
precondition(process.terminationStatus == 0)
