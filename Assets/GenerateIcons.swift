import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// The approved Switch track mark uses a 64 × 64 coordinate system, with Y down.
func drawMark(in context: CGContext, color: CGColor) {
    context.setFillColor(color)
    context.setStrokeColor(color)
    context.setLineWidth(5.5)
    context.setLineCap(.square)
    context.setLineJoin(.round)
    context.move(to: CGPoint(x: 10, y: 44))
    context.addLine(to: CGPoint(x: 20, y: 44))
    context.addCurve(to: CGPoint(x: 44, y: 20),
                     control1: CGPoint(x: 30, y: 44), control2: CGPoint(x: 31, y: 20))
    context.addLine(to: CGPoint(x: 51, y: 20))
    context.move(to: CGPoint(x: 44, y: 12))
    context.addLine(to: CGPoint(x: 53, y: 20))
    context.addLine(to: CGPoint(x: 44, y: 28))
    context.strokePath()
    context.fillEllipse(in: CGRect(x: 5, y: 38, width: 12, height: 12))
    context.fill(CGRect(x: 35, y: 41, width: 19, height: 6))
}

let iconset = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let resources = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
let space = CGColorSpace(name: CGColorSpace.sRGB)!
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

func appTile(pixels: Int, to url: URL) {
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                            bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(pixels) / 64
    context.translateBy(x: 0, y: CGFloat(pixels))
    context.scaleBy(x: scale, y: -scale)
    let tile = CGPath(roundedRect: CGRect(x: 5, y: 5, width: 54, height: 54),
                      cornerWidth: 12, cornerHeight: 12, transform: nil)
    context.addPath(tile)
    context.setFillColor(CGColor(srgbRed: 255/255, green: 210/255, blue: 92/255, alpha: 1))
    context.fillPath()
    context.translateBy(x: 8, y: 8)
    context.scaleBy(x: 0.75, y: 0.75)
    drawMark(in: context, color: CGColor(srgbRed: 49/255, green: 37/255, blue: 54/255, alpha: 1))
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(destination), "Could not write icon")
}

for points in [16, 32, 128, 256, 512] {
    for density in [1, 2] {
        let suffix = density == 1 ? "" : "@2x"
        appTile(pixels: points * density,
                to: iconset.appendingPathComponent("icon_\(points)x\(points)\(suffix).png"))
    }
}

var page = CGRect(x: 0, y: 0, width: 18, height: 18)
let menuURL = resources.appendingPathComponent("SwitchTrackTemplate.pdf")
let pdf = CGContext(menuURL as CFURL, mediaBox: &page, nil)!
pdf.beginPDFPage(nil)
pdf.translateBy(x: 0, y: page.height)
pdf.scaleBy(x: page.width / 64, y: -page.height / 64)
drawMark(in: pdf, color: CGColor(gray: 0, alpha: 1))
pdf.endPDFPage()
pdf.closePDF()
