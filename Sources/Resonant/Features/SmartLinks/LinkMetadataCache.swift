import AppKit
import LinkPresentation
import Observation
import UniformTypeIdentifiers

@MainActor
@Observable
final class LinkMetadataCache {

    private var cache: [String: NSImage] = [:]
    private var inFlight: Set<String> = []

    func image(for urlString: String) -> NSImage? {
        cache[urlString]
    }

    func fetchIfNeeded(for urlString: String) async {
        guard cache[urlString] == nil, !inFlight.contains(urlString) else { return }
        inFlight.insert(urlString)
        defer { inFlight.remove(urlString) }

        if let image = await fetchOGImage(for: urlString) {
            cache[urlString] = image
            return
        }

        if let image = await fetchDuckDuckGoFavicon(for: urlString) {
            cache[urlString] = image
        }
    }

    // MARK: - Private

    private func fetchOGImage(for urlString: String) async -> NSImage? {
        let normalized = urlString.hasPrefix("http") ? urlString : "https://\(urlString)"
        guard let url = URL(string: normalized) else { return nil }

        let provider = LPMetadataProvider()
        do {
            let metadata = try await provider.startFetchingMetadata(for: url)
            guard let imageProvider = metadata.imageProvider ?? metadata.iconProvider else { return nil }
            let data = try await loadData(from: imageProvider, contentType: .image)
            return NSImage(data: data)
        } catch {
            return nil
        }
    }

    private nonisolated func loadData(from provider: NSItemProvider, contentType: UTType) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadDataRepresentation(for: contentType) { data, error in
                if let data {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: error ?? URLError(.badServerResponse))
                }
            }
        }
    }

    private func fetchDuckDuckGoFavicon(for urlString: String) async -> NSImage? {
        let normalized = urlString.hasPrefix("http") ? urlString : "https://\(urlString)"
        guard let url = URL(string: normalized),
              let host = url.host else { return nil }
        guard let faviconURL = URL(string: "https://www.google.com/s2/favicons?domain=\(host)&sz=64") else { return nil }

        do {
            let (data, _) = try await URLSession.shared.data(from: faviconURL)
            return NSImage(data: data)
        } catch {
            return nil
        }
    }
}
