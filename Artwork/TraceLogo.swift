import Foundation
import CoreGraphics
import ImageIO

// Traces the WireGuard logo (a black disc with a white dragon on a white page) into
// polygons, the outline of the disc and the outlines of the dragon with its holes, and
// prints Sources/WireGuardShape.swift. The logo itself is not in the repository:
//
//   xcrun swiftc -O Artwork/TraceLogo.swift -o "$TMPDIR/trace-logo"
//   "$TMPDIR/trace-logo" wireguard-logo.png > Sources/WireGuardShape.swift

let url = URL(fileURLWithPath: CommandLine.arguments[1])
let source = CGImageSourceCreateWithURL(url as CFURL, nil)!
let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
let w = image.width, h = image.height
var pixels = [UInt8](repeating: 0, count: w * h * 4)
let context = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
// Rows come out top first in this bitmap.
func lum(_ x: Int, _ y: Int) -> Double {
    let i = (y * w + x) * 4
    return (0.299 * Double(pixels[i]) + 0.587 * Double(pixels[i + 1]) + 0.114 * Double(pixels[i + 2])) / 255
}

// The page outside the disc: white pixels reached from the border.
var outside = [Bool](repeating: false, count: w * h)
var stack: [(Int, Int)] = []
for x in 0..<w { stack.append((x, 0)); stack.append((x, h - 1)) }
for y in 0..<h { stack.append((0, y)); stack.append((w - 1, y)) }
while let (x, y) = stack.popLast() {
    guard x >= 0, y >= 0, x < w, y < h, !outside[y * w + x], lum(x, y) > 0.5 else { continue }
    outside[y * w + x] = true
    stack.append((x + 1, y)); stack.append((x - 1, y)); stack.append((x, y + 1)); stack.append((x, y - 1))
}

/// Marching squares on a field, at 0.5. Returns closed polylines in pixel units.
func contours(_ field: (Int, Int) -> Double) -> [[CGPoint]] {
    // Pad the field with zeros so every outline closes.
    func f(_ x: Int, _ y: Int) -> Double { (x < 0 || y < 0 || x >= w || y >= h) ? 0 : field(x, y) }
    struct Key: Hashable { let x: Int, y: Int, vertical: Bool }
    var points: [Key: CGPoint] = [:]
    var links: [Key: [Key]] = [:]
    func edgePoint(_ k: Key) -> CGPoint {
        if let p = points[k] { return p }
        let (x0, y0) = (k.x, k.y)
        let (x1, y1) = k.vertical ? (k.x, k.y + 1) : (k.x + 1, k.y)
        let a = f(x0, y0), b = f(x1, y1)
        let t = (0.5 - a) / (b - a)
        let p = CGPoint(x: Double(x0) + t * Double(x1 - x0) + 0.5, y: Double(y0) + t * Double(y1 - y0) + 0.5)
        points[k] = p
        return p
    }
    for y in -1..<h {
        for x in -1..<w {
            let tl = f(x, y) > 0.5, tr = f(x + 1, y) > 0.5, br = f(x + 1, y + 1) > 0.5, bl = f(x, y + 1) > 0.5
            let top = Key(x: x, y: y, vertical: false), bottom = Key(x: x, y: y + 1, vertical: false)
            let left = Key(x: x, y: y, vertical: true), right = Key(x: x + 1, y: y, vertical: true)
            var edges: [Key] = []
            if tl != tr { edges.append(top) }
            if tr != br { edges.append(right) }
            if br != bl { edges.append(bottom) }
            if bl != tl { edges.append(left) }
            var pairs: [(Key, Key)] = []
            if edges.count == 2 { pairs = [(edges[0], edges[1])] }
            if edges.count == 4 {
                // A saddle: keep the bright corners apart.
                if tl { pairs = [(top, left), (right, bottom)] } else { pairs = [(top, right), (left, bottom)] }
            }
            for (a, b) in pairs {
                _ = edgePoint(a); _ = edgePoint(b)
                links[a, default: []].append(b)
                links[b, default: []].append(a)
            }
        }
    }
    var seen = Set<Key>()
    var loops: [[CGPoint]] = []
    for start in links.keys where !seen.contains(start) {
        var loop: [CGPoint] = []
        var previous: Key? = nil
        var current = start
        while !seen.contains(current) {
            seen.insert(current)
            loop.append(points[current]!)
            let next = links[current]!.first { $0 != previous && !seen.contains($0) }
            guard let next else { break }
            previous = current
            current = next
        }
        if loop.count > 8 { loops.append(loop) }
    }
    return loops
}

/// Douglas–Peucker on a closed polyline.
func simplify(_ points: [CGPoint], _ tolerance: Double) -> [CGPoint] {
    func distance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let length = (dx * dx + dy * dy).squareRoot()
        if length == 0 { return ((p.x - a.x) * (p.x - a.x) + (p.y - a.y) * (p.y - a.y)).squareRoot() }
        return abs(dy * p.x - dx * p.y + b.x * a.y - b.y * a.x) / length
    }
    func run(_ pts: ArraySlice<CGPoint>) -> [CGPoint] {
        guard pts.count > 2 else { return Array(pts) }
        let a = pts.first!, b = pts.last!
        var worst = 0.0, index = pts.startIndex
        for i in pts.indices.dropFirst().dropLast() {
            let d = distance(pts[i], a, b)
            if d > worst { worst = d; index = i }
        }
        if worst <= tolerance { return [a, b] }
        let left = run(pts[pts.startIndex...index])
        let right = run(pts[index...])
        return left.dropLast() + right
    }
    // Split the loop at its farthest point from the start, so both halves are open.
    let far = points.indices.max { a, b in
        let da = hypot(points[a].x - points[0].x, points[a].y - points[0].y)
        let db = hypot(points[b].x - points[0].x, points[b].y - points[0].y)
        return da < db
    }!
    let first = run(points[0...far])
    let second = run(ArraySlice(points[far...] + [points[0]]))
    return Array(first.dropLast() + second.dropLast())
}

// The dragon: bright pixels that are not the page.
let dragon = contours { x, y in outside[y * w + x] ? 0 : lum(x, y) }
// The disc: everything that is not the page, with its soft edge.
let disc = contours { x, y in outside[y * w + x] ? 1 - lum(x, y) : 1 }

func emit(_ name: String, _ loops: [[CGPoint]], tolerance: Double) {
    let scale = 100.0 / Double(w)
    print("    static let \(name): [[CGPoint]] = [")
    for loop in loops.sorted(by: { $0.count > $1.count }) {
        let simple = simplify(loop, tolerance)
        let text = simple.map { String(format: "(%.1f,%.1f)", $0.x * scale, $0.y * scale) }.joined(separator: ",")
        print("        pts(\"\(text)\"),")
    }
    print("    ]")
}
print("""
import CoreGraphics

// Generated by Artwork/TraceLogo.swift from the WireGuard logo: do not edit by hand.

/// The WireGuard logo in a box of 100 by 100 (y down): the outline of the disc, and the
/// dragon (body, head with its crest, fin; the eye is a hole). Filled together even-odd,
/// the dragon is cut out of the disc, as in the logo.
enum WireGuardShape {
    static func pts(_ text: String) -> [CGPoint] {
        text.split(separator: "(").compactMap { item in
            let numbers = item.split { $0 == "," || $0 == ")" }.compactMap { Double($0) }
            return numbers.count >= 2 ? CGPoint(x: numbers[0], y: numbers[1]) : nil
        }
    }
""")
emit("dragon", dragon, tolerance: 0.6)
emit("disc", disc.filter { $0.count > 200 }, tolerance: 0.6)
print("}")
