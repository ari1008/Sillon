// Dessine l'icône de Sillon : swift icone.swift sortie.png [clair|sombre|teinte]
import AppKit
let a = CommandLine.arguments, mode = a.count > 2 ? a[2] : "clair", n = 1024.0
let sp = CGColorSpace(name: CGColorSpace.sRGB)!
let c = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0, space: sp, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
func col(_ h: Int, _ al: Double = 1) -> CGColor { CGColor(colorSpace: sp, components: [Double(h>>16&255)/255, Double(h>>8&255)/255, Double(h&255)/255, al])! }
let bg: (Int, Int), line: Int, accent: Int
switch mode { case "sombre": (bg, line, accent) = ((0x15211E, 0x0B1210), 0xE9DFC8, 0xFF7A45)
case "teinte": (bg, line, accent) = ((0x000000, 0x000000), 0xB0B0B0, 0xFFFFFF)
default: (bg, line, accent) = ((0x1F6B5C, 0x0F4138), 0xF6ECD6, 0xFF7A45) }
c.drawLinearGradient(CGGradient(colorsSpace: sp, colors: [col(bg.0), col(bg.1)] as CFArray, locations: [0, 1])!, start: CGPoint(x: 0, y: n), end: CGPoint(x: n, y: 0), options: [])
let o = CGPoint(x: n/2, y: n/2); c.setLineCap(.round)
func arc(_ r: Double, _ from: Double, _ to: Double, _ w: Double, _ k: CGColor) {
  c.setStrokeColor(k); c.setLineWidth(w); c.addArc(center: o, radius: r, startAngle: from * .pi/180, endAngle: to * .pi/180, clockwise: false); c.strokePath() }
// Trois sillons ; celui du milieu est coupé : le passage sauté.
arc(372, 0, 360, 44, col(line, 0.95))
arc(272, 78, 372, 44, col(line, 0.95))
arc(272, 32, 58, 44, col(accent))
arc(172, 0, 360, 44, col(line, 0.95))
// Triangle de lecture au centre
c.setFillColor(col(line)); c.setStrokeColor(col(line)); c.setLineJoin(.round); c.setLineWidth(26)
c.move(to: CGPoint(x: 474, y: 580)); c.addLine(to: CGPoint(x: 474, y: 444)); c.addLine(to: CGPoint(x: 590, y: 512)); c.closePath(); c.drawPath(using: .fillStroke)
try NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: a[1]))
