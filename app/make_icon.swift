// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 darkfiber-lab
//
// Renders SimpleView's app icon (1024×1024 PNG). Usage: make_icon <output.png>
// The design: a photo (sun over mountains) with a play badge — "pictures and videos".
// build.sh turns the PNG into AppIcon.icns.

import AppKit
import CoreGraphics

let size = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

func linearGradient(_ colors: [CGColor], from: CGPoint, to: CGPoint) {
    let g = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
    ctx.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

// 1. Rounded-square body on the standard macOS icon grid (824 pt body, 100 pt margin).
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let bodyPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: rgb(0x000000, 0.35))
ctx.addPath(bodyPath)
ctx.setFillColor(rgb(0x4B3FE0))
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(bodyPath)
ctx.clip()
linearGradient([rgb(0x6C4DFF), rgb(0x2A8BF2), rgb(0x16C6D3)],
               from: CGPoint(x: 160, y: 924), to: CGPoint(x: 864, y: 100))
// Soft highlight across the top.
linearGradient([rgb(0xFFFFFF, 0.18), rgb(0xFFFFFF, 0)],
               from: CGPoint(x: 512, y: 924), to: CGPoint(x: 512, y: 560))
ctx.restoreGState()

// 2. The photo: white card with a picture inside.
let card = CGRect(x: 214, y: 292, width: 596, height: 452)
let cardPath = CGPath(roundedRect: card, cornerWidth: 56, cornerHeight: 56, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: rgb(0x0B1040, 0.40))
ctx.addPath(cardPath)
ctx.setFillColor(rgb(0xFFFFFF))
ctx.fillPath()
ctx.restoreGState()

let picture = card.insetBy(dx: 34, dy: 34)
let picturePath = CGPath(roundedRect: picture, cornerWidth: 28, cornerHeight: 28, transform: nil)
ctx.saveGState()
ctx.addPath(picturePath)
ctx.clip()
// Sky.
linearGradient([rgb(0x1B2366), rgb(0x3B4FB8)],
               from: CGPoint(x: 0, y: picture.maxY), to: CGPoint(x: 0, y: picture.minY))
// Sun.
ctx.setFillColor(rgb(0xFFC94A))
ctx.fillEllipse(in: CGRect(x: picture.maxX - 190, y: picture.maxY - 170, width: 112, height: 112))
// Back mountain.
ctx.beginPath()
ctx.move(to: CGPoint(x: picture.minX + 150, y: picture.minY))
ctx.addLine(to: CGPoint(x: picture.minX + 360, y: picture.minY + 250))
ctx.addLine(to: CGPoint(x: picture.maxX + 40, y: picture.minY))
ctx.closePath()
ctx.setFillColor(rgb(0x2FB5D6))
ctx.fillPath()
// Front mountain.
ctx.beginPath()
ctx.move(to: CGPoint(x: picture.minX - 40, y: picture.minY))
ctx.addLine(to: CGPoint(x: picture.minX + 170, y: picture.minY + 200))
ctx.addLine(to: CGPoint(x: picture.minX + 400, y: picture.minY))
ctx.closePath()
ctx.setFillColor(rgb(0x5EE0C8))
ctx.fillPath()
ctx.restoreGState()

// 3. Play badge overlapping the card's lower-right corner.
let badgeCenter = CGPoint(x: 772, y: 310)
let badgeRadius: CGFloat = 118
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: rgb(0x0B1040, 0.45))
ctx.setFillColor(rgb(0xFFFFFF))
ctx.fillEllipse(in: CGRect(x: badgeCenter.x - badgeRadius, y: badgeCenter.y - badgeRadius,
                           width: badgeRadius * 2, height: badgeRadius * 2))
ctx.restoreGState()
// Triangle, nudged right so it looks optically centred.
let t: CGFloat = 52
ctx.beginPath()
ctx.move(to: CGPoint(x: badgeCenter.x - t * 0.75, y: badgeCenter.y + t))
ctx.addLine(to: CGPoint(x: badgeCenter.x - t * 0.75, y: badgeCenter.y - t))
ctx.addLine(to: CGPoint(x: badgeCenter.x + t * 1.05, y: badgeCenter.y))
ctx.closePath()
ctx.setFillColor(rgb(0x5A48F5))
ctx.setLineJoin(.round)
ctx.setLineWidth(18)
ctx.setStrokeColor(rgb(0x5A48F5))
ctx.drawPath(using: .fillStroke)

let image = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: image)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
