import Foundation

// Run the shipped picture media assembly with in-memory PNGs, without Anki or user media writes.
let manager = try String(contentsOfFile: "Core/AnkiManager.swift", encoding: .utf8)
let start = manager.range(of: "        let pictureSource:")!.lowerBound
let end = manager.range(of: "        if !videoScreenshotFields.isEmpty {", range: start..<manager.endIndex)!.lowerBound
let assembly = String(manager[start..<end])
let panel = try String(contentsOfFile: "NativeMac/QuickLookupPanelController.swift", encoding: .utf8)
precondition(panel.contains("screenshotPNG: screenshotPNG"), "Every panel must retain the root screenshot")
precondition(panel.contains("screenshotPNG = nil"), "Closing must release the screenshot")
let session = try String(contentsOfFile: "Features/ExternalOCR/ExternalOCRSession.swift", encoding: .utf8)
precondition(session.contains("let image = validation.snapshot.image"), "Use the recognized crop, never recapture at mining time")
precondition(session.contains("throw ExternalOCRSessionError.screenshotEncodingFailed"))
precondition(session.contains("validation.screenshotTask == nil"), "Concurrent selections share PNG encoding")
let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ocr-picture-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }
let fixture = """
import AppKit
import CryptoKit
extension Data {
    var sha1: String { Insecure.SHA1.hash(data: self).map { String(format: "%02x", $0) }.joined() }
}
struct Configuration {
    let compressImages: Bool
    let imageCompressionFormat: AnkiImageCompressionFormat = .jpeg
    let imageCompressionQuality: Double = 0.8
}
func safeMediaExtension(_ ext: String, fallback: String) -> String { ext.isEmpty ? fallback : ext }
func writeDirectMedia(data: Data, filename: String, mediaDirectory: URL) throws -> String {
    throw NSError(domain: "fixture", code: 1)
}
func setDirectMediaFields(_ names: [String], markup: String, fields: inout [String: String]) { preconditionFailure("No disk writes") }
func directImageMarkup(filename: String) -> String { "<img src='" + filename + "'>" }
func payload(_ context: MiningContext, mapping: [String:String], compress: Bool = false, direct: URL? = nil) -> [String:Any] {
    let pictureFields = mapping.filter { $0.value == Handlebars.bookCover.rawValue }.map(\\.key)
    let configuration = Configuration(compressImages: compress)
    let directMediaDirectory = direct
    var fields: [String:String] = [:]
    var note: [String:Any] = [:]
\(assembly)
    return note
}
@main struct Tests {
    static func main() {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 30, pixelsHigh: 50,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let png = bitmap.representation(using: .png, properties: [:])!
        let context = MiningContext(sentence: "漫画を読む", documentTitle: nil, coverURL: nil, screenshotPNG: png)
        let mapping = AnkiFieldTemplate.autofilledMappings(noteType: "Lapis", availableFields: ["Picture"], existing: [:])
        let result = payload(context, mapping: mapping)
        let picture = (result["picture"] as! [[String:Any]])[0]
        precondition(picture["fields"] as! [String] == ["Picture"])
        precondition(Data(base64Encoded: picture["data"] as! String) == png)
        precondition(picture["filename"] as! String == "hoshi_external_ocr_" + png.sha1 + ".png")
        let compressed = (payload(context, mapping: mapping, compress: true)["picture"] as! [[String:Any]])[0]
        let compressedData = Data(base64Encoded: compressed["data"] as! String)!
        let decoded = NSBitmapImageRep(data: compressedData)!
        precondition(decoded.pixelsWide == 30 && decoded.pixelsHigh == 50)
        precondition((compressed["filename"] as! String).hasSuffix(".jpg"))
        precondition(payload(context, mapping: ["Picture":""]).isEmpty, "Explicitly disabled mappings remain disabled")
        let ordinary = MiningContext(sentence: "text", documentTitle: nil, coverURL: nil)
        precondition(payload(ordinary, mapping: mapping).isEmpty)
        let fallback = payload(context, mapping: mapping, direct: URL(fileURLWithPath: "/disposable-unavailable"))
        precondition((fallback["picture"] as! [[String:Any]])[0]["data"] as! String == png.base64EncodedString())
        precondition(payload(context, mapping: mapping)["picture"] != nil, "Frozen payload survives another source context")
    }
}
"""
let input = directory.appendingPathComponent("main.swift")
let executable = directory.appendingPathComponent("test")
try fixture.write(to: input, atomically: true, encoding: .utf8)
func run(_ args: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: args[0])
    process.arguments = Array(args.dropFirst())
    try process.run()
    process.waitUntilExit()
    precondition(process.terminationStatus == 0)
}
try run(["/usr/bin/xcrun", "swiftc", "-parse-as-library", "Models/Anki.swift", "Core/AnkiMediaProcessor.swift", input.path, "-o", executable.path])
try run([executable.path])
print("PASS: frozen external OCR PNG, Picture mapping, compression, media fallback and opt-out")
