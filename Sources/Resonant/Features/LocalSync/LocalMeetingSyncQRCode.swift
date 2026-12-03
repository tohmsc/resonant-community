import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Darwin
import Foundation

/// Generates crisp QR code PNG data URLs via `CIQRCodeGenerator` and detects a local LAN IPv4
/// hint for Simulator/direct fallback alongside Bonjour `_resonant-sync._tcp`.
enum LocalMeetingSyncQRCode {

    /// Renders `payload` as a crisp monochrome QR code PNG encoded as a `data:image/png;base64,...` URL.
    static func pngDataURL(for payload: String, targetPixels: Int = 280) -> String? {
        guard let data = payload.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"

        guard let outputImage = filter.outputImage else { return nil }
        let extent = outputImage.extent
        guard extent.width > 0, extent.height > 0 else { return nil }

        let scale = max(1.0, floor(CGFloat(targetPixels) / max(extent.width, extent.height)))
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))

        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }

        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let pngData = rep.representation(using: .png, properties: [:]) else { return nil }
        return "data:image/png;base64,\(pngData.base64EncodedString())"
    }

    /// Best-effort non-loopback IPv4 address on Wi-Fi (`en0`/`en1`) to embed as an optional direct
    /// fallback hint in the pairing payload (primarily useful for iOS Simulator and restrictive LANs).
    static func preferredLocalIPv4Address() -> String? {
        var addressPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addressPointer) == 0, let first = addressPointer else { return nil }
        defer { freeifaddrs(addressPointer) }

        var fallback: String?
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            guard isUp && isRunning && !isLoopback,
                  let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let ip = String(cString: hostname)
            guard !ip.hasPrefix("169.254.") else { continue }

            let name = String(cString: current.pointee.ifa_name)
            if name == "en0" {
                return ip
            }
            if fallback == nil {
                fallback = ip
            }
        }
        return fallback ?? "127.0.0.1"
    }
}
