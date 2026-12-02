import SwiftUI

// The marks of the two VPN protocols, before the name of a VPN profile. One colour, the
// foreground style of the view, like an SF Symbol. Stylized from the OpenVPN and
// WireGuard logos (trademarks of their owners), only to say which protocol a profile uses.

/// A path drawn in a box of 100 by 100, scaled into a square of `size`.
private func scaled(_ path: Path, _ size: CGFloat) -> Path {
    path.applying(CGAffineTransform(scaleX: size / 100, y: size / 100))
}

/// OpenVPN: a ring open at the bottom, and a keyhole inside it. Measured on the logo:
/// the ring is centred at (50, 48), 48 outside and 29.5 inside; its ends are cut
/// slanting, the outer edge at 121° and 59°, the inner edge at 137° and 43° (y down,
/// 90° is the bottom).
struct OpenVPNMark: View {
    var size: CGFloat = 13

    static let shape: Path = {
        let centre = CGPoint(x: 50, y: 48)
        func point(_ radius: Double, _ degrees: Double) -> CGPoint {
            let angle = degrees * .pi / 180
            return CGPoint(x: centre.x + radius * cos(angle), y: centre.y + radius * sin(angle))
        }
        var path = Path()
        let outer = (0...72).map { point(48, 121 + Double($0) * (298.0 / 72)) }
        let inner = (0...72).map { point(29.5, 137 + Double($0) * (266.0 / 72)) }
        path.move(to: outer[0])
        for p in outer.dropFirst() { path.addLine(to: p) }
        for p in inner.reversed() { path.addLine(to: p) }
        path.closeSubpath()
        path.addEllipse(in: CGRect(x: 33.4, y: 33.4, width: 33.4, height: 31.3))
        path.move(to: CGPoint(x: 44.2, y: 60))
        path.addLine(to: CGPoint(x: 56.1, y: 60))
        path.addLine(to: CGPoint(x: 62.3, y: 96))
        path.addLine(to: CGPoint(x: 37.8, y: 96))
        path.closeSubpath()
        return path
    }()

    var body: some View {
        scaled(Self.shape, size).fill().frame(width: size, height: size)
    }
}

/// WireGuard: the dragon cut out of its disc, traced from the logo
/// (Sources/WireGuardShape.swift).
struct WireGuardMark: View {
    var size: CGFloat = 13

    static let shape: Path = {
        var path = Path()
        for loop in WireGuardShape.disc + WireGuardShape.dragon where !loop.isEmpty {
            path.move(to: loop[0])
            for p in loop.dropFirst() { path.addLine(to: p) }
            path.closeSubpath()
        }
        return path
    }()

    var body: some View {
        scaled(Self.shape, size).fill(style: FillStyle(eoFill: true)).frame(width: size, height: size)
    }
}

/// The mark of a kind: the protocol for a VPN, a door for a knocking profile.
struct KindMark: View {
    let kind: Kind
    var size: CGFloat = 13

    var body: some View {
        switch kind {
        case .openvpn: OpenVPNMark(size: size)
        case .wireguard: WireGuardMark(size: size)
        case .door:
            Image(systemName: ProfileLook.doorSymbol).font(.system(size: size * 0.8, weight: .semibold))
                .frame(width: size, height: size)
        }
    }
}
