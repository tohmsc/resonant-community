import AppKit
import Foundation

/// A face for people without a photo: the icon of their company's website,
/// taken from the email domain. Asks only the company's own site (never a
/// third-party favicon service), skips personal mail providers, and caches
/// hits and misses on disk.
actor DomainIconFetcher {
    static let shared = DomainIconFetcher()

    /// Mail providers anyone can sign up for: their icon says nothing about the person.
    static let personalDomains: Set<String> = [
        "gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "hotmail.co.uk", "live.com", "msn.com",
        "icloud.com", "me.com", "mac.com", "yahoo.com", "yahoo.co.uk", "ymail.com", "rocketmail.com",
        "proton.me", "protonmail.com", "protonmail.ch", "pm.me", "aol.com", "gmx.com", "gmx.de", "gmx.net",
        "web.de", "t-online.de", "freenet.de", "hey.com", "fastmail.com", "fastmail.fm", "zoho.com", "zohomail.com",
        "yandex.com", "yandex.ru", "mail.ru", "mail.com", "tutanota.com", "tuta.io", "tutamail.com",
        "qq.com", "163.com", "126.com", "naver.com", "orange.fr", "free.fr", "laposte.net", "libero.it",
        "skiff.com", "duck.com", "privaterelay.appleid.com", "example.com",
    ]

    static func isPersonal(_ domain: String) -> Bool {
        let d = domain.lowercased()
        if personalDomains.contains(d) { return true }
        // Calendar rooms and groups (resource.calendar.google.com), Yahoo/Hotmail country domains.
        if d.hasSuffix("calendar.google.com") || d.hasPrefix("yahoo.") || d.hasPrefix("hotmail.") || d.hasPrefix("outlook.") { return true }
        return false
    }

    static func normalized(_ raw: String) -> String? {
        let d = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard d.count <= 253, d.contains("."), !d.hasPrefix("."), !d.hasSuffix("."),
              d.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }),
              !isPersonal(d) else { return nil }
        return d
    }

    private var memory: [String: String?] = [:]
    private var inFlight: [String: Task<String?, Never>] = [:]
    private let missTTL: TimeInterval = 7 * 24 * 3600

    private lazy var cacheDir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("Resonant/domain-icons", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 8
        config.httpCookieStorage = nil
        config.httpAdditionalHeaders = ["User-Agent": "Mozilla/5.0 (Macintosh) Resonant"]
        return URLSession(configuration: config)
    }()

    /// PNG data URLs keyed by domain; domains with no usable icon are left out.
    func icons(for domains: [String]) async -> [String: String] {
        let wanted = Array(Set(domains.compactMap(Self.normalized))).prefix(48)
        var out: [String: String] = [:]
        await withTaskGroup(of: (String, String?).self) { group in
            for d in wanted { group.addTask { (d, await self.icon(for: d)) } }
            for await (d, url) in group { if let url { out[d] = url } }
        }
        return out
    }

    func icon(for domain: String) async -> String? {
        if let hit = memory[domain] { return hit }
        if let task = inFlight[domain] { return await task.value }
        let task = Task { await self.load(domain) }
        inFlight[domain] = task
        let value = await task.value
        inFlight[domain] = nil
        memory[domain] = value
        return value
    }

    private func load(_ domain: String) async -> String? {
        let png = cacheDir.appendingPathComponent("\(domain).png")
        let miss = cacheDir.appendingPathComponent("\(domain).miss")
        if let data = try? Data(contentsOf: png) { return "data:image/png;base64," + data.base64EncodedString() }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: miss.path),
           let date = attrs[.modificationDate] as? Date, Date().timeIntervalSince(date) < missTTL {
            return nil
        }
        for candidate in await candidates(for: domain) {
            guard let data = await fetch(candidate, domain: domain), let pngData = Self.squarePNG(from: data) else { continue }
            try? pngData.write(to: png, options: .atomic)
            return "data:image/png;base64," + pngData.base64EncodedString()
        }
        FileManager.default.createFile(atPath: miss.path, contents: nil)
        return nil
    }

    /// Big icons first: apple-touch-icon, the page's own <link rel=icon>, then favicon.ico.
    private func candidates(for domain: String) async -> [URL] {
        var urls: [URL] = []
        for host in [domain, "www.\(domain)"] {
            if let u = URL(string: "https://\(host)/apple-touch-icon.png") { urls.append(u) }
        }
        if let home = URL(string: "https://\(domain)/"), let html = await fetch(home, domain: domain, maxBytes: 400_000).flatMap({ String(data: $0, encoding: .utf8) ?? String(data: $0, encoding: .isoLatin1) }) {
            urls.append(contentsOf: Self.iconLinks(in: html, base: home).filter { Self.isAllowed($0, domain: domain) })
        }
        for host in [domain, "www.\(domain)"] {
            if let u = URL(string: "https://\(host)/favicon.ico") { urls.append(u) }
        }
        return urls
    }

    /// `<link rel="icon" | "apple-touch-icon" href=…>` in the page, largest first.
    static func iconLinks(in html: String, base: URL) -> [URL] {
        let pattern = #"<link\b[^>]*>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let ns = html as NSString
        var found: [(URL, Int)] = []
        for match in regex.matches(in: html, range: NSRange(location: 0, length: min(ns.length, 200_000))) {
            let tag = ns.substring(with: match.range)
            guard let rel = attribute("rel", in: tag)?.lowercased(), rel.contains("icon"),
                  !rel.contains("mask"),
                  let href = attribute("href", in: tag), let url = URL(string: href, relativeTo: base)?.absoluteURL,
                  url.scheme == "https" || url.scheme == "http"
            else { continue }
            if url.pathExtension.lowercased() == "svg" { continue } // NSImage can't be relied on for SVG favicons
            let size = attribute("sizes", in: tag).flatMap { Int($0.lowercased().split(separator: "x").first ?? "") } ?? (rel.contains("apple") ? 180 : 32)
            found.append((url, size))
        }
        return found.sorted { $0.1 > $1.1 }.map(\.0)
    }

    static func attribute(_ name: String, in tag: String) -> String? {
        let pattern = "\\b\(name)\\s*=\\s*(\"([^\"]*)\"|'([^']*)'|([^\\s>]+))"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let m = regex.firstMatch(in: tag, range: NSRange(location: 0, length: (tag as NSString).length)) else { return nil }
        for i in 2...4 {
            let r = m.range(at: i)
            if r.location != NSNotFound { return (tag as NSString).substring(with: r) }
        }
        return nil
    }

    /// Fetches only from the attendee's own domain over https, never from a
    /// private or loopback address, and stops reading at `maxBytes`. The
    /// domain comes from someone else's email, so it's untrusted input.
    private func fetch(_ url: URL, domain: String, maxBytes: Int = 1_000_000) async -> Data? {
        guard Self.isAllowed(url, domain: domain), await Self.resolvesPublicly(url.host ?? "") else { return nil }
        let guardDelegate = SameDomainRedirects(domain: domain)
        guard let (bytes, response) = try? await session.bytes(from: url, delegate: guardDelegate),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              http.expectedContentLength <= Int64(maxBytes),
              let final = http.url, Self.isAllowed(final, domain: domain)
        else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxBytes { bytes.task.cancel(); return nil }
            }
        } catch { return nil }
        return data.isEmpty ? nil : data
    }

    /// https on the domain itself or one of its subdomains.
    static func isAllowed(_ url: URL, domain: String) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
              url.port == nil || url.port == 443 else { return false }
        return host == domain || host.hasSuffix("." + domain)
    }

    /// Every address the host resolves to is public (not loopback, private,
    /// link-local, CGNAT or unique-local), so a hostile domain can't point
    /// the app at services on your network.
    static func resolvesPublicly(_ host: String) async -> Bool {
        await Task.detached(priority: .utility) { () -> Bool in
            var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                                 ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
            var result: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, "443", &hints, &result) == 0, let first = result else { return false }
            defer { freeaddrinfo(first) }
            var any = false
            for info in sequence(first: first, next: { $0.pointee.ai_next }) {
                guard let addr = info.pointee.ai_addr else { continue }
                any = true
                if addr.pointee.sa_family == sa_family_t(AF_INET) {
                    let v4 = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                    let b = withUnsafeBytes(of: v4) { Array($0) }
                    if isPrivateIPv4(b) { return false }
                } else if addr.pointee.sa_family == sa_family_t(AF_INET6) {
                    let v6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                    let b = withUnsafeBytes(of: v6) { Array($0) }
                    if isPrivateIPv6(b) { return false }
                } else {
                    return false
                }
            }
            return any
        }.value
    }

    static func isPrivateIPv4(_ b: [UInt8]) -> Bool {
        guard b.count == 4 else { return true }
        switch (b[0], b[1]) {
        case (0, _), (10, _), (127, _): return true
        case (169, 254), (192, 168): return true
        case (172, 16...31): return true
        case (100, 64...127): return true // CGNAT
        case (198, 18...19): return true
        default: return b[0] >= 224 // multicast and reserved
        }
    }

    static func isPrivateIPv6(_ b: [UInt8]) -> Bool {
        guard b.count == 16 else { return true }
        if b.allSatisfy({ $0 == 0 }) || (b[0..<15].allSatisfy { $0 == 0 } && b[15] == 1) { return true } // :: and ::1
        if b[0] & 0xFE == 0xFC { return true }               // fc00::/7 unique local
        if b[0] == 0xFE && b[1] & 0xC0 == 0x80 { return true } // fe80::/10 link-local
        if b[0] == 0xFF { return true }                      // multicast
        if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xFF && b[11] == 0xFF { return isPrivateIPv4(Array(b[12..<16])) } // v4-mapped
        return false
    }

    /// A 64×64 PNG, or nil when the bytes aren't an image worth showing.
    static func squarePNG(from data: Data, pixels: Int = 64) -> Data? {
        guard let image = NSImage(data: data) else { return nil }
        // Pick the largest bitmap in an .ico; reject 1px trackers and tiny junk.
        let best = image.representations.max { $0.pixelsWide < $1.pixelsWide }
        let side = max(best?.pixelsWide ?? Int(image.size.width), best?.pixelsHigh ?? Int(image.size.height))
        guard side >= 16 else { return nil }
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: pixels, height: pixels)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }
}

/// Follows a redirect only when it stays on https within the attendee's domain.
private final class SameDomainRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let domain: String
    init(domain: String) { self.domain = domain }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, DomainIconFetcher.isAllowed(url, domain: domain) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
