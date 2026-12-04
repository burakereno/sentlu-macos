import AppKit

// Run with `swift script/generate_dev_icon.swift` after updating Sentlu's production artwork.
let assets = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Mailflare/Assets.xcassets")
let check = CommandLine.arguments.contains("--check")
let source = assets.appendingPathComponent("AppIcon.appiconset")
let destination = assets.appendingPathComponent("AppIcon-Dev.appiconset")
if !check {
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
}

func save(_ data: Data, as filename: String) throws {
    let file = destination.appendingPathComponent(filename)
    if (try? Data(contentsOf: file)) == data { return }
    if check {
        FileHandle.standardError.write(Data("Out of date: \(file.path)\n".utf8))
        exit(EXIT_FAILURE)
    }
    try data.write(to: file, options: .atomic)
}

struct Catalog: Decodable {
    struct Image: Decodable { let filename: String }
    let images: [Image]
}
let contents = try Data(contentsOf: source.appendingPathComponent("Contents.json"))
for entry in try JSONDecoder().decode(Catalog.self, from: contents).images {
    let original = try Data(contentsOf: source.appendingPathComponent(entry.filename))
    guard let image = NSBitmapImageRep(data: original), image.pixelsWide == image.pixelsHigh else {
        fatalError("Invalid icon: \(entry.filename)")
    }
    let size = image.pixelsWide
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
        fatalError("Could not create a \(size)-pixel bitmap")
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    image.draw(in: NSRect(x: 0, y: 0, width: size, height: size))

    // MacPurge's development badge, drawn at each native icon resolution.
    let scale = CGFloat(size) / 1024
    let badge = NSRect(x: 478 * scale, y: 94 * scale, width: 454 * scale, height: 208 * scale)
    NSColor(calibratedRed: 0.96, green: 0.40, blue: 0.10, alpha: 1).setFill()
    NSBezierPath(roundedRect: badge, xRadius: 55 * scale, yRadius: 55 * scale).fill()
    let label = "DEV" as NSString
    let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 145 * scale, weight: .heavy), .foregroundColor: NSColor.white
    ]
    let text = label.size(withAttributes: attributes)
    label.draw(at: NSPoint(x: badge.midX - text.width / 2, y: badge.midY - text.height / 2),
               withAttributes: attributes)
    NSGraphicsContext.restoreGraphicsState()

    guard let png = bitmap.representation(using: .png, properties: [:]) else {
        fatalError("Could not encode \(entry.filename)")
    }
    try save(png, as: entry.filename)
}
try save(contents, as: "Contents.json")
