import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Export only the 1280×720 CSS canvas from a 2× Chop web preview capture.
let directory = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "/tmp")
for variant in ["light", "dark", "tabs"] {
  let input = directory.appendingPathComponent("chop-composition-\(variant).jpg")
  let output = URL(fileURLWithPath: "docs/images/chop-macos-\(variant).jpg")
  guard let source = CGImageSourceCreateWithURL(input as CFURL, nil),
    let full = CGImageSourceCreateImageAtIndex(source, 0, nil),
    full.width == 2656, full.height == 1840,
    let canvas = full.cropping(to: CGRect(x: 0, y: 320, width: 2560, height: 1440)),
    let context = CGContext(
      data: nil, width: 1280, height: 720, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
  else { fatalError("Unexpected capture: \(input.path)") }
  context.interpolationQuality = .high
  context.draw(canvas, in: CGRect(x: 0, y: 0, width: 1280, height: 720))
  guard let image = context.makeImage(),
    let destination = CGImageDestinationCreateWithURL(
      output as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
  else { fatalError("Cannot export: \(output.path)") }
  CGImageDestinationAddImage(
    destination, image, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
  guard CGImageDestinationFinalize(destination) else { fatalError("Cannot write: \(output.path)") }
  print(output.path)
}
