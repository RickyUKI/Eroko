// Run from the repository root with "xcrun swift tools/eroko_icons.swift".
// Both the in-app mark and every asset scale are drawn from this single outline.
import AppKit
import ImageIO
import UniformTypeIdentifiers

func icon(_ edge: Int, mac: Bool) -> CGImage {
    let context = CGContext(data: nil, width: edge, height: edge, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: (mac ? CGImageAlphaInfo.premultipliedLast : CGImageAlphaInfo.noneSkipLast).rawValue)!
    let size = CGFloat(edge)
    context.translateBy(x: 0, y: size)
    context.scaleBy(x: size/100, y: -size/100)
    if mac {
        context.translateBy(x: 8, y: 8)
        context.scaleBy(x: 0.84, y: 0.84)
        context.addPath(CGPath(roundedRect: CGRect(x: 0,y: 0,width: 100,height: 100),cornerWidth: 22,cornerHeight: 22,transform: nil))
        context.clip()
    }
    func color(_ value: Int) -> CGColor {
        .init(red: CGFloat(value >> 16)/255, green: CGFloat(value >> 8 & 255)/255, blue: CGFloat(value & 255)/255, alpha: 1)
    }
    let wash = CGGradient(colorsSpace: nil, colors: [color(0x8580FF), color(0x5347D7), color(0x211457)] as CFArray, locations:[0,0.55,1])!
    context.drawLinearGradient(wash, start: CGPoint(x: 6,y: 0), end: CGPoint(x: 86,y: 100), options:[.drawsBeforeStartLocation,.drawsAfterEndLocation])
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.setLineWidth(11)
    context.move(to: CGPoint(x: 28,y: 55))
    context.addLine(to: CGPoint(x: 71,y: 43))
    context.addCurve(to: CGPoint(x: 27,y: 58),control1: CGPoint(x: 64,y: 14), control2: CGPoint(x: 20,y: 24))
    context.addCurve(to: CGPoint(x: 59,y: 73),control1: CGPoint(x: 30,y: 72), control2: CGPoint(x: 45,y: 79))
    context.setStrokeColor(color(0xFFFFFF))
    context.strokePath()
    context.setFillColor(color(0xFFB38A))
    context.fillEllipse(in: CGRect(x: 66,y: 53,width: 15,height: 15))
    return context.makeImage()!
}

let root = URL(fileURLWithPath: "clients/apple/App/Assets.xcassets")
func save(_ image: CGImage, as file: URL) {
    let output = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(output, image, nil)
    precondition(CGImageDestinationFinalize(output))
}
let icons = root.appendingPathComponent("AppIcon.appiconset")
struct Catalog: Decodable {
    struct Item: Decodable { let filename, size, scale, idiom: String }
    let images: [Item]
}
let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: icons.appendingPathComponent("Contents.json")))
for item in catalog.images {
    let pixels = Double(item.size.split(separator: "x")[0])! * Double(item.scale.dropLast())!
    save(icon(Int(pixels), mac: item.idiom == "mac"), as: icons.appendingPathComponent(item.filename))
}
let mark = root.appendingPathComponent("ErokoMark.imageset")
try FileManager.default.createDirectory(at: mark, withIntermediateDirectories: true)
save(icon(256,mac:false), as: mark.appendingPathComponent("ErokoMark.png"))
try #"{"images":[{"idiom":"universal","filename":"ErokoMark.png","scale":"1x"}],"info":{"version":1,"author":"xcode"}}"#
    .write(to: mark.appendingPathComponent("Contents.json"), atomically:true, encoding:.utf8)
