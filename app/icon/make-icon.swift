import AppKit

struct Palette {
    let background: String
    let light: String
    let slot: String
    let lightOnWhite: String
    let slotOnWhite: String
}

let palettes = [
    "wine": Palette(background: "7a2341", light: "f9cdd9", slot: "e49ab0", lightOnWhite: "e0607f", slotOnWhite: "c77a92"),
    "navy": Palette(background: "3b4a86", light: "a9ddf7", slot: "8e9be0", lightOnWhite: "4cb4ec", slotOnWhite: "6f7fc8"),
]
let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count <= 1, let palette = palettes[arguments.first ?? "wine"] else {
    FileHandle.standardError.write(Data("usage: swift make-icon.swift [\(palettes.keys.sorted().joined(separator: "|"))]\n".utf8))
    exit(1)
}

let canvas = 1024
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let bundle = root.deletingLastPathComponent().appendingPathComponent("Resources/AppIcon.icon")
let ictool = "/Applications/Icon Composer.app/Contents/Executables/ictool"

func color(_ hex: String, scale: Double = 1) -> String {
    let rgb = UInt32(hex, radix: 16)!
    return "display-p3:" + [rgb >> 16, rgb >> 8 & 0xff, rgb & 0xff].map { String(format: "%.3f", Double($0) / 255 * scale) }.joined(separator: ",") + ",1.00000"
}

let white = "display-p3:1.000,1.000,1.000,1.00000"
let barX = 192, barWidth = 640, barHeight = 168, barGap = 40, barRadius = 56
let barTop = (canvas - 3 * barHeight - 2 * barGap) / 2
let rows = (0..<3).map { barTop + $0 * (barHeight + barGap) }

let bars = rows.map { "<rect x=\"\(barX)\" y=\"\($0)\" width=\"\(barWidth)\" height=\"\(barHeight)\" rx=\"\(barRadius)\"/>" }.joined()
let lights = rows.map { "<circle cx=\"\(barX + 100)\" cy=\"\($0 + barHeight / 2)\" r=\"32\"/>" }.joined()
let slots = rows.map { "<rect x=\"\(barX + barWidth - 224)\" y=\"\($0 + barHeight / 2 - 16)\" width=\"160\" height=\"32\" rx=\"16\"/>" }.joined()

func svg(_ body: String) -> String {
    "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"\(canvas)\" height=\"\(canvas)\" viewBox=\"0 0 \(canvas) \(canvas)\"><g fill=\"#ffffff\">\(body)</g></svg>\n"
}

struct Layer {
    let name: String
    let body: String
    let light: String
    let dark: String
}

struct Group {
    let name: String
    let layers: [Layer]
    let shadow: Double
    let translucency: Double
}

let groups = [
    Group(name: "Signals", layers: [
        Layer(name: "lights", body: lights, light: color(palette.lightOnWhite), dark: color(palette.light)),
        Layer(name: "slots", body: slots, light: color(palette.slotOnWhite), dark: color(palette.slot)),
    ], shadow: 0.3, translucency: 0),
    Group(name: "Servers", layers: [
        Layer(name: "bars", body: bars, light: white, dark: color(palette.background)),
    ], shadow: 0.5, translucency: 0.2),
]

let assets = bundle.appendingPathComponent("Assets")
try? FileManager.default.removeItem(at: bundle)
try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
for layer in groups.flatMap(\.layers) {
    try svg(layer.body).write(to: assets.appendingPathComponent("\(layer.name).svg"), atomically: true, encoding: .utf8)
}

let background = ["automatic-gradient": color(palette.background)]
let icon: [String: Any] = [
    "fill": background,
    "fill-specializations": [
        ["value": background],
        ["appearance": "dark", "value": ["automatic-gradient": color(palette.background, scale: 0.2)]],
    ],
    "groups": groups.map { group in
        [
            "name": group.name,
            "layers": group.layers.map { layer in
                [
                    "name": layer.name,
                    "image-name": "\(layer.name).svg",
                    "fill-specializations": [
                        ["value": ["solid": layer.light]],
                        ["appearance": "dark", "value": ["solid": layer.dark]],
                    ],
                ] as [String: Any]
            },
            "shadow": ["kind": "neutral", "opacity": group.shadow],
            "translucency": ["enabled": group.translucency > 0, "value": group.translucency],
            "specular": true,
        ] as [String: Any]
    },
    "supported-platforms": ["squares": "shared"],
]
try JSONSerialization.data(withJSONObject: icon, options: [.prettyPrinted, .sortedKeys]).write(to: bundle.appendingPathComponent("icon.json"))

let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("fleet-icon-\(getpid())")
try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: scratch) }

func render(_ rendition: String, size: Int) throws -> NSImage {
    let out = scratch.appendingPathComponent("\(rendition)-\(size).png")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: ictool)
    process.arguments = [bundle.path, "--export-image", "--output-file", out.path, "--platform", "iOS", "--rendition", rendition,
                         "--width", "\(size)", "--height", "\(size)", "--scale", "1"]
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0, let image = NSImage(contentsOf: out) else { throw CocoaError(.fileReadCorruptFile) }
    return image
}

let renditions = [("Default", false), ("Dark", true), ("TintedLight", false), ("TintedDark", true)]
let tile = 512, pad = 48, smallSizes = [128, 88, 64, 40]
let width = renditions.count * (tile + pad) + pad
let height = pad + tile + pad + 128 + pad
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                           hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
for (index, (rendition, dark)) in renditions.enumerated() {
    let x = pad / 2 + index * (tile + pad)
    (dark ? NSColor(white: 0.11, alpha: 1) : NSColor(white: 0.92, alpha: 1)).setFill()
    NSRect(x: x, y: 0, width: tile + pad, height: height).fill()
    try render(rendition, size: tile).draw(in: NSRect(x: x + pad / 2, y: height - pad - tile, width: tile, height: tile))
    var smallX = x + pad / 2
    for size in smallSizes {
        try render(rendition, size: size).draw(in: NSRect(x: smallX, y: pad + 128 - size, width: size, height: size))
        smallX += size + 24
    }
}
try rep.representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent("preview.png"))
print("wrote \(bundle.path) and \(root.appendingPathComponent("preview.png").path)")
