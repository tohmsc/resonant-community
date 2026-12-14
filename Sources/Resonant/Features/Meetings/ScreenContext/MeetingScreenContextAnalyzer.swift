import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Fingerprinted visual representation of the shared-stage ROI for fast perceptual diffing.
struct FrameFingerprint: Equatable, Sendable {
    var dhash: UInt64
    var blockLuma: [Float]
    var visualComplexity: Double
}

/// Settled frame awaiting OCR & semantic extraction.
struct PendingSceneCandidate: Sendable {
    var fingerprint: FrameFingerprint
    var capturedAtSeconds: Double
    var cue: ScreenShareCue
    var captureSource: ScreenCaptureSource
    var windowTitle: String
    var changeScore: Double
}

/// Result of feeding one frame into `ScreenSceneTracker`.
enum TrackerStepOutcome: Sendable {
    case unchangedExtended
    case pendingStabilize
    case readyToAnalyze(PendingSceneCandidate)
}

/// Pure algorithms for share-cue parsing, perceptual scene transitions, chrome scrubbing,
/// layout-aware OCR classification, entity extraction, and timeline formatting.
enum MeetingScreenContextAnalyzer {
    static let maxScenesPerMeeting = 60
    static let maxOcrTextChars = 4500
    static let sceneChangeThreshold = 0.085
    static let sceneSettleDeltaMax = 0.045
    static let scrollCoalesceJaccardMin = 0.78

    // MARK: - Share & Presenter Cues

    static func parseShareCue(
        appName: String,
        windowTitle: String,
        uiTexts: [String]
    ) -> ScreenShareCue {
        var allTexts: [String] = []
        let trimmedTitle = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            allTexts.append(trimmedTitle)
        }
        for raw in uiTexts {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && trimmed.count <= 140 {
                allTexts.append(trimmed)
            }
        }

        for text in allTexts {
            let lower = text.lowercased()
            if lower.contains("you are screen sharing")
                || lower.contains("you're screen sharing")
                || lower.contains("you are sharing your screen")
                || lower.contains("you're presenting")
                || lower.contains("you are presenting")
                || lower == "stop sharing"
                || lower == "stop presenting" {
                return ScreenShareCue(
                    isSharing: true,
                    presenter: "You",
                    isLocalShare: true,
                    appName: appName
                )
            }
        }

        for text in allTexts {
            if let presenter = extractPresenter(fromCueText: text) {
                return ScreenShareCue(
                    isSharing: true,
                    presenter: presenter,
                    isLocalShare: false,
                    appName: appName
                )
            }
        }

        let lowerTitle = trimmedTitle.lowercased()
        if lowerTitle.contains("zoom sharing")
            || lowerTitle.contains("screen share")
            || lowerTitle.contains("presenting") {
            return ScreenShareCue(
                isSharing: true,
                presenter: nil,
                isLocalShare: false,
                appName: appName
            )
        }

        return ScreenShareCue(
            isSharing: false,
            presenter: nil,
            isLocalShare: false,
            appName: appName
        )
    }

    private static func extractPresenter(fromCueText raw: String) -> String? {
        let lower = raw.lowercased()
        if let range = lower.range(of: "you are viewing ") {
            let tail = String(raw[range.upperBound...])
            return cleanPresenterTail(tail, suffixes: ["'s screen", "\u{2019}s screen", " screen"])
        }
        if let range = lower.range(of: " is sharing") {
            let head = String(raw[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !head.isEmpty && head.count <= 60 && !head.lowercased().contains("you") {
                return cleanPresenterName(head)
            }
        }
        if let range = lower.range(of: " is presenting") {
            let head = String(raw[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !head.isEmpty && head.count <= 60 && !head.lowercased().contains("you") {
                return cleanPresenterName(head)
            }
        }
        if lower.hasPrefix("presenting:") || lower.hasPrefix("shared by ") {
            let dropCount = lower.hasPrefix("presenting:") ? "presenting:".count : "shared by ".count
            let idx = raw.index(raw.startIndex, offsetBy: dropCount)
            let name = cleanPresenterName(String(raw[idx...]))
            return name.isEmpty ? nil : name
        }
        return nil
    }

    private static func cleanPresenterTail(_ tail: String, suffixes: [String]) -> String? {
        var working = tail
        for suffix in suffixes {
            if let r = working.lowercased().range(of: suffix) {
                working = String(working[..<r.lowerBound])
                break
            }
        }
        let cleaned = cleanPresenterName(working)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func cleanPresenterName(_ raw: String) -> String {
        let trimmed = raw
            .replacingOccurrences(of: "|", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 48 ? String(trimmed.prefix(48)) : trimmed
    }

    // MARK: - Perceptual Fingerprinting

    static func computeFrameFingerprint(cgImage: CGImage) -> FrameFingerprint? {
        let w = cgImage.width
        let h = cgImage.height
        guard w >= 16, h >= 16 else { return nil }

        // Downsample stage ROI to 32x18 luminance buffer for fast dHash + 16x9 block delta.
        let sampleW = 32
        let sampleH = 18
        guard let lumaGrid = sampleRoiLumaGrid(cgImage: cgImage, outW: sampleW, outH: sampleH) else {
            return nil
        }

        // Compute 64-bit dHash over 9x8 downsampled matrix.
        var dhash: UInt64 = 0
        var bit = 0
        for gy in 0..<8 {
            let rowStart = (gy * sampleH / 8) * sampleW
            var prev = lumaGrid[rowStart]
            for gx in 1..<9 {
                let col = min(sampleW - 1, gx * sampleW / 9)
                let cur = lumaGrid[rowStart + col]
                if cur > prev {
                    dhash |= (1 << UInt64(bit))
                }
                prev = cur
                bit += 1
            }
        }

        // Compute 16x9 mean block luminance and visual edge variance.
        var blockLuma = [Float](repeating: 0, count: 144)
        for by in 0..<9 {
            for bx in 0..<16 {
                let x0 = bx * 2
                let y0 = by * 2
                let sum = lumaGrid[y0 * sampleW + x0]
                    + lumaGrid[y0 * sampleW + x0 + 1]
                    + lumaGrid[(y0 + 1) * sampleW + x0]
                    + lumaGrid[(y0 + 1) * sampleW + x0 + 1]
                blockLuma[by * 16 + bx] = sum * 0.25
            }
        }

        var edgeEnergy: Double = 0
        var edgeCount = 0
        for by in 0..<9 {
            for bx in 0..<15 {
                edgeEnergy += Double(abs(blockLuma[by * 16 + bx] - blockLuma[by * 16 + bx + 1]))
                edgeCount += 1
            }
        }
        let complexity = edgeCount > 0 ? min(1.0, (edgeEnergy / Double(edgeCount)) / 64.0) : 0.0
        return FrameFingerprint(dhash: dhash, blockLuma: blockLuma, visualComplexity: complexity)
    }

    static func isFrameBlank(cgImage: CGImage) -> Bool {
        guard let fp = computeFrameFingerprint(cgImage: cgImage) else { return true }
        guard let minVal = fp.blockLuma.min(), let maxVal = fp.blockLuma.max() else { return true }
        return (maxVal - minVal) < 4.0 && maxVal < 20.0
    }

    static func fingerprintDistance(_ a: FrameFingerprint, _ b: FrameFingerprint) -> Double {
        let hamming = (a.dhash ^ b.dhash).nonzeroBitCount
        let dhashDelta = Double(hamming) / 64.0
        let count = min(a.blockLuma.count, b.blockLuma.count)
        guard count > 0 else { return dhashDelta }
        var l1Sum: Double = 0
        for idx in 0..<count {
            l1Sum += Double(abs(a.blockLuma[idx] - b.blockLuma[idx]))
        }
        let lumaDelta = (l1Sum / Double(count)) / 255.0
        return (dhashDelta * 0.55) + (lumaDelta * 0.45)
    }

    private static func sampleRoiLumaGrid(cgImage: CGImage, outW: Int, outH: Int) -> [Float]? {
        let roiX = Int(Double(cgImage.width) * 0.04)
        let roiY = Int(Double(cgImage.height) * 0.06)
        let roiW = max(1, Int(Double(cgImage.width) * 0.92))
        let roiH = max(1, Int(Double(cgImage.height) * 0.88))
        let cropRect = CGRect(x: roiX, y: roiY, width: roiW, height: roiH)
        let source = cgImage.cropping(to: cropRect) ?? cgImage

        let bytesPerRow = outW * 4
        var rgba = [UInt8](repeating: 0, count: outH * bytesPerRow)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &rgba,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        ctx.interpolationQuality = .low
        ctx.draw(source, in: CGRect(x: 0, y: 0, width: outW, height: outH))

        var out = [Float](repeating: 0, count: outW * outH)
        for i in 0..<(outW * outH) {
            let base = i * 4
            let r = Float(rgba[base])
            let g = Float(rgba[base + 1])
            let b = Float(rgba[base + 2])
            out[i] = 0.299 * r + 0.587 * g + 0.114 * b
        }
        return out
    }

    // MARK: - Chrome Scrubber, Classifier & Entity Extractor

    static func scrubConferencingChrome(_ lines: [OcrTextLine]) -> [OcrTextLine] {
        let chromePhrases: Set<String> = [
            "mute", "unmute", "start video", "stop video", "participants",
            "chat", "share screen", "share", "stop share", "stop sharing",
            "stop presenting", "record", "pause", "reactions", "more",
            "leave", "leave meeting", "end", "end call", "security",
            "raise hand", "view", "gallery", "speaker view", "show captions",
            "turn on captions", "present now", "you are screen sharing",
            "you're screen sharing", "request control", "give control"
        ]

        return lines.filter { line in
            let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return false }
            let lower = trimmed.lowercased()
            if lower.hasPrefix("you are viewing ")
                || lower.hasPrefix("you're viewing ")
                || lower.contains("'s screen")
                || lower.contains("\u{2019}s screen") {
                return false
            }
            if chromePhrases.contains(lower) {
                return false
            }
            let inBottomDock = line.yNorm >= 0.89 && trimmed.count <= 28
            let inTopBanner = line.yNorm <= 0.055 && trimmed.count <= 40 && (lower.contains("zoom") || lower.contains("meet") || lower.contains("teams"))
            if inBottomDock || inTopBanner {
                return false
            }
            return true
        }
    }

    static func inferSceneTitle(lines: [OcrTextLine], fallback: String) -> String {
        guard !lines.isEmpty else {
            return fallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Shared screen" : fallback
        }
        var bestText = ""
        var bestScore = -1.0
        for line in lines.prefix(16) {
            let clean = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.count < 4 || clean.count > 100 { continue }
            let topBias = max(0.0, 1.0 - line.yNorm)
            let heightBonus = line.heightNorm * 14.0
            let score = topBias + heightBonus
            if score > bestScore {
                bestScore = score
                bestText = clean
            }
        }
        if !bestText.isEmpty {
            return bestText
        }
        if let first = lines.first?.text.trimmingCharacters(in: .whitespacesAndNewlines), !first.isEmpty {
            return String(first.prefix(90))
        }
        return fallback.isEmpty ? "Shared screen" : fallback
    }

    static func classifySceneKind(
        lines: [OcrTextLine],
        windowTitle: String,
        visualComplexity: Double
    ) -> ScreenSceneKind {
        let joined = lines.map(\.text).joined(separator: "\n")
        let lower = (joined + " " + windowTitle).lowercased()

        let codeHits = ["func ", "fn ", "import ", "const ", "let ", "class ", "struct ", "enum ", "return ", "async ", "=>", "{", "}"]
            .filter { joined.contains($0) }.count
        if codeHits >= 3 {
            return .code
        }
        if lower.contains("$ ") || lower.contains("zsh") || lower.contains("bash") || lower.contains("cargo test") || lower.contains("npm run") {
            return .terminal
        }
        if joined.contains("https://") || joined.contains("http://") || lower.contains(".com/") {
            if lines.count <= 18 && visualComplexity > 0.25 {
                return .dashboard
            }
            return .browser
        }
        if lower.contains("fig") || lower.contains("architecture") || lower.contains("pipeline") || lower.contains("sequence") || (visualComplexity > 0.30 && lines.count <= 14) {
            return .diagram
        }
        let metricHits = extractMetrics(from: joined).count
        if metricHits >= 3 && (lower.contains("latency") || lower.contains("p99") || lower.contains("arr") || lower.contains("chart") || lower.contains("dashboard")) {
            return .dashboard
        }
        if lower.contains("sheet") || lower.contains("excel") || (metricHits >= 4 && lines.count >= 8) {
            return .spreadsheet
        }
        if lines.count <= 12 && lines.contains(where: { $0.heightNorm >= 0.045 }) {
            return .slide
        }
        if lines.count >= 12 {
            return .document
        }
        return visualComplexity > 0.24 ? .slide : .screen
    }

    static func extractEntities(from text: String) -> ScreenSceneEntities {
        var urls: [String] = []
        var filesAndTickets: [String] = []
        var metrics: [String] = []
        var terms: [String] = []

        var seenUrls = Set<String>()
        var seenFiles = Set<String>()
        var seenMetrics = Set<String>()
        var seenTerms = Set<String>()

        let rawTokens = text.components(separatedBy: .whitespacesAndNewlines)
        for raw in rawTokens {
            let cleaned = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:()[]{}<>\"'"))
            if cleaned.isEmpty { continue }

            if (cleaned.hasPrefix("https://") || cleaned.hasPrefix("http://")) && cleaned.count > 10 {
                if seenUrls.insert(cleaned.lowercased()).inserted && urls.count < 10 {
                    urls.append(cleaned)
                }
                continue
            }
            if isTicketKey(cleaned) || isFileOrPathToken(cleaned) {
                if seenFiles.insert(cleaned.lowercased()).inserted && filesAndTickets.count < 12 {
                    filesAndTickets.append(cleaned)
                }
                continue
            }
            if isMetricToken(cleaned) {
                if seenMetrics.insert(cleaned.lowercased()).inserted && metrics.count < 12 {
                    metrics.append(cleaned)
                }
                continue
            }
            if cleaned.count >= 3 && cleaned.count <= 32 {
                let allUpperAcronym = cleaned.count >= 2 && cleaned.count <= 6 && cleaned.allSatisfy { $0.isASCII && ($0.isUppercase || $0.isNumber) }
                let hasCamelOrSnake = cleaned.contains("_") || (cleaned.dropFirst().contains(where: { $0.isUppercase }) && cleaned.first?.isLetter == true)
                if (allUpperAcronym || hasCamelOrSnake) && seenTerms.insert(cleaned.lowercased()).inserted && terms.count < 20 {
                    terms.append(cleaned)
                }
            }
        }

        return ScreenSceneEntities(
            urls: urls,
            filesAndTickets: filesAndTickets,
            metrics: metrics,
            terms: terms
        )
    }

    private static func isTicketKey(_ token: String) -> Bool {
        let parts = token.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let prefix = parts[0]
        let num = parts[1]
        return (2...8).contains(prefix.count)
            && prefix.allSatisfy { $0.isASCII && $0.isUppercase }
            && (1...6).contains(num.count)
            && num.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func isFileOrPathToken(_ token: String) -> Bool {
        guard token.count >= 4, token.count <= 80 else { return false }
        guard let dot = token.lastIndex(of: ".") else { return false }
        let ext = String(token[token.index(after: dot)...]).lowercased()
        let allowedExt: Set<String> = ["rs", "swift", "ts", "tsx", "js", "jsx", "py", "go", "md", "sql", "json", "yaml", "yml", "csv", "pdf", "fig", "png", "toml"]
        guard allowedExt.contains(ext) else { return false }
        return token.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-/\\".contains($0)) }
    }

    private static func isMetricToken(_ token: String) -> Bool {
        guard token.contains(where: { $0.isASCII && $0.isNumber }) else { return false }
        if let first = token.first, "$€£".contains(first) {
            return token.dropFirst().first?.isNumber == true
        }
        if token.hasSuffix("%") {
            let trimmed = String(token.dropLast()).trimmingCharacters(in: CharacterSet(charactersIn: "+-"))
            return !trimmed.isEmpty && trimmed.allSatisfy { $0.isNumber || $0 == "." }
        }
        for suffix in ["ms", "fps", "GB", "MB", "KB", "x"] where token.hasSuffix(suffix) {
            let num = String(token.dropLast(suffix.count))
            return !num.isEmpty && num.allSatisfy { $0.isNumber || $0 == "." }
        }
        return false
    }

    private static func extractMetrics(from text: String) -> [String] {
        text.components(separatedBy: .whitespacesAndNewlines)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:()[]{}<>\"'")) }
            .filter(isMetricToken)
    }

    static func analyzeScreenLines(
        _ rawLines: [OcrTextLine],
        windowTitle: String,
        visualComplexity: Double
    ) -> ScreenFrameAnalysis {
        let scrubbed = scrubConferencingChrome(rawLines)
        let title = inferSceneTitle(lines: scrubbed, fallback: windowTitle)
        let kind = classifySceneKind(lines: scrubbed, windowTitle: windowTitle, visualComplexity: visualComplexity)
        let fullText = scrubbed.map(\.text).joined(separator: "\n")
        let bounded = String(fullText.prefix(maxOcrTextChars))
        let entities = extractEntities(from: bounded)
        let keyPoints = scrubbed
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0 != title && $0.count >= 12 && $0.count <= 160 }
            .prefix(4)
            .map { $0 }
        return ScreenFrameAnalysis(
            kind: kind,
            title: title,
            ocrText: bounded,
            keyPoints: Array(keyPoints),
            entities: entities,
            visualComplexity: visualComplexity
        )
    }

    static func shouldRequestVisualAI(
        mode: ScreenContextVisualAIMode,
        kind: ScreenSceneKind,
        visualComplexity: Double,
        ocrText: String
    ) -> Bool {
        switch mode {
        case .off:
            return false
        case .all:
            return true
        case .diagrams:
            if kind == .diagram || kind == .dashboard || kind == .slide {
                return true
            }
            return visualComplexity >= 0.26 || ocrText.count < 80
        }
    }

    static func parseVisionAIResponse(_ raw: String) -> (visualSummary: String, kind: ScreenSceneKind?, keyPoints: [String])? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("```") {
            let lines = cleaned.components(separatedBy: "\n")
            if lines.count >= 3 {
                cleaned = lines.dropFirst().dropLast().joined(separator: "\n")
            }
        }
        guard let first = cleaned.firstIndex(of: "{"),
              let last = cleaned.lastIndex(of: "}"),
              first < last else {
            return nil
        }
        let jsonSlice = String(cleaned[first...last])
        guard let data = jsonSlice.data(using: .utf8) else { return nil }
        struct Payload: Decodable {
            let visualSummary: String?
            let kind: String?
            let keyPoints: [String]?
        }
        do {
            let parsed = try JSONDecoder().decode(Payload.self, from: data)
            let summary = (parsed.visualSummary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !summary.isEmpty else { return nil }
            let kind = parsed.kind.map { ScreenSceneKind.fromWire($0) }
            let points = (parsed.keyPoints ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return (summary, kind, Array(points.prefix(4)))
        } catch {
            return nil
        }
    }

    // MARK: - Temporal Fusion & Markdown Helpers

    static func formatInterleavedContext(
        lines: [MeetingTranscriptLine],
        scenes: [MeetingScreenScene],
        maxChars: Int
    ) -> String {
        enum TimelineItem {
            case speech(MeetingTranscriptLine)
            case screen(MeetingScreenScene)
        }
        var timeline: [(offset: Double, order: Int, item: TimelineItem)] = []
        for line in lines {
            timeline.append((line.offsetSeconds, 1, .speech(line)))
        }
        for scene in scenes {
            timeline.append((scene.startedAtSeconds, 0, .screen(scene)))
        }
        timeline.sort { lhs, rhs in
            if lhs.offset != rhs.offset { return lhs.offset < rhs.offset }
            return lhs.order < rhs.order
        }

        var result = ""
        for entry in timeline {
            let formatted: String
            switch entry.item {
            case .speech(let l):
                formatted = "[\(l.formattedTimestamp)] \(l.speakerLabel): \(l.text)\n"
            case .screen(let s):
                let who = s.presenter ?? "Presenter"
                var line = "[\(formatTimestamp(s.startedAtSeconds))] [SCREEN · \(s.kind.displayLabel) · \(who)] \"\(s.title)\""
                if let vis = s.visualSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !vis.isEmpty {
                    line += " — Visual: \(String(vis.prefix(220)))"
                }
                let ocrPreview = String(s.ocrText.split(separator: "\n").prefix(6).joined(separator: " | ").prefix(260))
                if !ocrPreview.isEmpty {
                    line += " | On screen: \(ocrPreview)"
                }
                if !s.entities.metrics.isEmpty {
                    line += " | Metrics: \(s.entities.metrics.joined(separator: ", "))"
                }
                if !s.entities.urls.isEmpty {
                    line += " | Links: \(s.entities.urls.joined(separator: ", "))"
                }
                line += "\n"
                formatted = line
            }
            if result.count + formatted.count > maxChars { break }
            result += formatted
        }
        return result
    }

    static func formatSharedScreensMarkdown(_ scenes: [MeetingScreenScene]) -> String {
        guard !scenes.isEmpty else { return "" }
        var lines: [String] = []
        for scene in scenes {
            let ts = formatTimestamp(scene.startedAtSeconds)
            let dwell = Int(max(0, scene.dwellSeconds).rounded())
            let presenterTag: String
            if let presenter = scene.presenter?.trimmingCharacters(in: .whitespacesAndNewlines), !presenter.isEmpty {
                presenterTag = " · \(presenter)"
            } else {
                presenterTag = ""
            }
            lines.append("### (\(ts)) \(scene.title) [\(scene.kind.displayLabel) · \(dwell)s\(presenterTag)]")
            lines.append("")
            if let vis = scene.visualSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !vis.isEmpty {
                lines.append(vis)
                lines.append("")
            }
            if !scene.keyPoints.isEmpty {
                for kp in scene.keyPoints {
                    lines.append("- \(kp)")
                }
                lines.append("")
            }
            let chips = scene.entities.urls + scene.entities.filesAndTickets + scene.entities.metrics
            if !chips.isEmpty {
                lines.append("**Entities:** \(chips.joined(separator: ", "))")
                lines.append("")
            }
            let ocr = scene.ocrText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !ocr.isEmpty {
                lines.append("```text")
                lines.append(String(ocr.prefix(600)))
                lines.append("```")
                lines.append("")
            }
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func formatTimestamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }

    static func hasMeaningfulOcrTokens(_ text: String) -> Bool {
        text.split(whereSeparator: { $0.isWhitespace })
            .filter { $0.count >= 2 }
            .count >= 3
    }

    static func capScenes(
        _ scenes: [MeetingScreenScene],
        limit: Int = maxScenesPerMeeting
    ) -> [MeetingScreenScene] {
        guard limit > 0, scenes.count > limit else { return scenes }
        let lastIndex = scenes.count - 1
        let thinned = scenes.enumerated().compactMap { idx, scene in
            (idx % 2 == 0 || idx == lastIndex) ? scene : nil
        }
        return thinned.count > limit ? Array(thinned.suffix(limit)) : thinned
    }

    static func mergeScenes(
        prior: [MeetingScreenScene],
        incoming: [MeetingScreenScene]
    ) -> [MeetingScreenScene] {
        if incoming.isEmpty { return capScenes(prior) }
        if prior.isEmpty { return capScenes(incoming) }
        var entries: [(order: Int, scene: MeetingScreenScene)] = []
        var indexByID: [String: Int] = [:]
        for scene in prior + incoming {
            if let idx = indexByID[scene.id] {
                entries[idx].scene = scene
            } else {
                indexByID[scene.id] = entries.count
                entries.append((entries.count, scene))
            }
        }
        let sorted = entries
            .sorted { lhs, rhs in
                if lhs.scene.startedAtSeconds != rhs.scene.startedAtSeconds {
                    return lhs.scene.startedAtSeconds < rhs.scene.startedAtSeconds
                }
                return lhs.order < rhs.order
            }
            .map(\.scene)
        return capScenes(sorted)
    }

    static func tokenJaccard(_ a: String, _ b: String) -> Double {
        let setA = Set(a.lowercased().split(whereSeparator: { $0.isWhitespace }).filter { $0.count >= 2 }.map(String.init))
        let setB = Set(b.lowercased().split(whereSeparator: { $0.isWhitespace }).filter { $0.count >= 2 }.map(String.init))
        if setA.isEmpty || setB.isEmpty { return 0.0 }
        let inter = Double(setA.intersection(setB).count)
        let union = Double(setA.union(setB).count)
        return union > 0 ? inter / union : 0.0
    }

    static func resizeAndEncodePNG(cgImage: CGImage, maxWidth: Int) -> Data? {
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW > 0, srcH > 0 else { return nil }

        let targetImage: CGImage
        if maxWidth > 0 && srcW > maxWidth {
            let scale = Double(maxWidth) / Double(srcW)
            let dstH = max(1, Int((Double(srcH) * scale).rounded()))
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            guard let ctx = CGContext(
                data: nil,
                width: maxWidth,
                height: dstH,
                bitsPerComponent: 8,
                bytesPerRow: maxWidth * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                return nil
            }
            ctx.interpolationQuality = .medium
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: maxWidth, height: dstH))
            guard let scaled = ctx.makeImage() else { return nil }
            targetImage = scaled
        } else {
            targetImage = cgImage
        }

        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            outData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(dest, targetImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return outData as Data
    }
}

/// Stateful scene transition debouncer, dwell tracker, and scroll coalescer.
struct ScreenSceneTracker: Sendable {
    private(set) var scenes: [MeetingScreenScene] = []
    private var lastCommittedFP: FrameFingerprint?
    private var pending: PendingSceneCandidate?
    private var activeSceneOpen = false

    private mutating func extendOpenScene(to offsetSeconds: Double) {
        guard activeSceneOpen, let lastIdx = scenes.indices.last else { return }
        let clamped = max(0, offsetSeconds)
        scenes[lastIdx].endedAtSeconds = max(scenes[lastIdx].endedAtSeconds, clamped)
        scenes[lastIdx].dwellSeconds = max(0, scenes[lastIdx].endedAtSeconds - scenes[lastIdx].startedAtSeconds)
    }

    mutating func endActiveInterval(atOffset offsetSeconds: Double) {
        extendOpenScene(to: offsetSeconds)
        activeSceneOpen = false
        pending = nil
        lastCommittedFP = nil
    }

    mutating func observeFrame(
        fingerprint: FrameFingerprint,
        offsetSeconds: Double,
        cue: ScreenShareCue,
        captureSource: ScreenCaptureSource,
        windowTitle: String,
        immediate: Bool
    ) -> TrackerStepOutcome {
        let clamped = max(0, offsetSeconds)

        if immediate {
            let score = lastCommittedFP.map { MeetingScreenContextAnalyzer.fingerprintDistance($0, fingerprint) } ?? 1.0
            pending = nil
            lastCommittedFP = fingerprint
            return .readyToAnalyze(
                PendingSceneCandidate(
                    fingerprint: fingerprint,
                    capturedAtSeconds: clamped,
                    cue: cue,
                    captureSource: captureSource,
                    windowTitle: windowTitle,
                    changeScore: score
                )
            )
        }

        if var pend = pending {
            pending = nil
            let settleDelta = MeetingScreenContextAnalyzer.fingerprintDistance(pend.fingerprint, fingerprint)
            if settleDelta <= MeetingScreenContextAnalyzer.sceneSettleDeltaMax {
                pend.fingerprint = fingerprint
                lastCommittedFP = fingerprint
                return .readyToAnalyze(pend)
            }
            let baseChange = lastCommittedFP.map { MeetingScreenContextAnalyzer.fingerprintDistance($0, fingerprint) } ?? 1.0
            pending = PendingSceneCandidate(
                fingerprint: fingerprint,
                capturedAtSeconds: clamped,
                cue: cue,
                captureSource: captureSource,
                windowTitle: windowTitle,
                changeScore: baseChange
            )
            return .pendingStabilize
        }

        guard let lastFP = lastCommittedFP else {
            pending = PendingSceneCandidate(
                fingerprint: fingerprint,
                capturedAtSeconds: clamped,
                cue: cue,
                captureSource: captureSource,
                windowTitle: windowTitle,
                changeScore: 1.0
            )
            return .pendingStabilize
        }

        let delta = MeetingScreenContextAnalyzer.fingerprintDistance(lastFP, fingerprint)
        if delta >= MeetingScreenContextAnalyzer.sceneChangeThreshold {
            pending = PendingSceneCandidate(
                fingerprint: fingerprint,
                capturedAtSeconds: clamped,
                cue: cue,
                captureSource: captureSource,
                windowTitle: windowTitle,
                changeScore: delta
            )
            return .pendingStabilize
        }

        extendOpenScene(to: clamped)
        return .unchangedExtended
    }

    mutating func commitAnalyzed(
        offsetSeconds: Double,
        cue: ScreenShareCue,
        captureSource: ScreenCaptureSource,
        analysis: ScreenFrameAnalysis,
        changeScore: Double,
        hasThumbnail: Bool
    ) -> (scene: MeetingScreenScene, isNew: Bool) {
        let clamped = max(0, offsetSeconds)

        if let lastIdx = scenes.indices.last {
            let last = scenes[lastIdx]
            let samePresenter = last.presenter == cue.presenter
            let sameKind = last.kind == analysis.kind
            let canCoalesceScroll = activeSceneOpen
                && captureSource != .manual
                && last.captureSource != .manual
                && samePresenter
                && sameKind
                && MeetingScreenContextAnalyzer.hasMeaningfulOcrTokens(last.ocrText)
                && MeetingScreenContextAnalyzer.hasMeaningfulOcrTokens(analysis.ocrText)
                && MeetingScreenContextAnalyzer.tokenJaccard(last.ocrText, analysis.ocrText) >= MeetingScreenContextAnalyzer.scrollCoalesceJaccardMin
            if canCoalesceScroll {
                scenes[lastIdx].ocrText = mergeOcr(existing: last.ocrText, incoming: analysis.ocrText)
                scenes[lastIdx].entities = mergeEntities(dst: last.entities, src: analysis.entities)
                scenes[lastIdx].endedAtSeconds = max(last.endedAtSeconds, clamped)
                scenes[lastIdx].dwellSeconds = max(0, scenes[lastIdx].endedAtSeconds - scenes[lastIdx].startedAtSeconds)
                scenes[lastIdx].frameCount += 1
                if hasThumbnail {
                    scenes[lastIdx].hasThumbnail = true
                }
                activeSceneOpen = true
                return (scenes[lastIdx], false)
            }
            extendOpenScene(to: clamped)
        }

        if scenes.count >= MeetingScreenContextAnalyzer.maxScenesPerMeeting {
            scenes = scenes.enumerated().compactMap { $0.offset % 2 == 0 ? $0.element : nil }
        }

        let roundedScore = (changeScore * 100.0).rounded() / 100.0
        let scene = MeetingScreenScene(
            id: UUID().uuidString.lowercased(),
            startedAtSeconds: clamped,
            endedAtSeconds: clamped,
            dwellSeconds: 0,
            presenter: cue.presenter,
            captureSource: captureSource,
            appName: cue.appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : cue.appName,
            kind: analysis.kind,
            title: analysis.title,
            ocrText: analysis.ocrText,
            visualSummary: nil,
            keyPoints: analysis.keyPoints,
            entities: analysis.entities,
            changeScore: roundedScore,
            frameCount: 1,
            hasThumbnail: hasThumbnail
        )
        scenes.append(scene)
        activeSceneOpen = true
        return (scene, true)
    }

    mutating func updateSceneMetadata(
        id: String,
        visualSummary: String?,
        kind: ScreenSceneKind,
        keyPoints: [String],
        hasThumbnail: Bool
    ) {
        guard let idx = scenes.firstIndex(where: { $0.id == id }) else { return }
        if let visualSummary, !visualSummary.isEmpty {
            scenes[idx].visualSummary = visualSummary
        }
        scenes[idx].kind = kind
        scenes[idx].keyPoints = keyPoints
        scenes[idx].hasThumbnail = hasThumbnail
    }

    mutating func finalizeDwell(finalOffsetSeconds: Double) {
        extendOpenScene(to: finalOffsetSeconds)
        activeSceneOpen = false
    }

    private func mergeOcr(existing: String, incoming: String) -> String {
        let existingSet = Set(existing.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
        var out = existing
        for line in incoming.split(separator: "\n") {
            let trimmed = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if !existingSet.contains(trimmed.lowercased()) {
                out += out.isEmpty ? trimmed : "\n\(trimmed)"
            }
        }
        return String(out.prefix(MeetingScreenContextAnalyzer.maxOcrTextChars))
    }

    private func mergeEntities(dst: ScreenSceneEntities, src: ScreenSceneEntities) -> ScreenSceneEntities {
        func mergeUnique(_ base: [String], adding: [String], cap: Int) -> [String] {
            var out = base
            var seen = Set(base.map { $0.lowercased() })
            for item in adding where out.count < cap {
                if seen.insert(item.lowercased()).inserted {
                    out.append(item)
                }
            }
            return out
        }
        return ScreenSceneEntities(
            urls: mergeUnique(dst.urls, adding: src.urls, cap: 10),
            filesAndTickets: mergeUnique(dst.filesAndTickets, adding: src.filesAndTickets, cap: 12),
            metrics: mergeUnique(dst.metrics, adding: src.metrics, cap: 12),
            terms: mergeUnique(dst.terms, adding: src.terms, cap: 20)
        )
    }
}
