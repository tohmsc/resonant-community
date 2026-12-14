import Foundation

/// Visual content category for a captured meeting screen scene.
enum ScreenSceneKind: String, Codable, CaseIterable, Sendable {
    case slide
    case code
    case document
    case spreadsheet
    case diagram
    case dashboard
    case browser
    case terminal
    case screen

    var displayLabel: String {
        switch self {
        case .slide: return "Slide"
        case .code: return "Code"
        case .document: return "Document"
        case .spreadsheet: return "Spreadsheet"
        case .diagram: return "Diagram"
        case .dashboard: return "Dashboard"
        case .browser: return "Browser"
        case .terminal: return "Terminal"
        case .screen: return "Screen"
        }
    }

    static func fromWire(_ raw: String) -> Self {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "slide", "slides", "presentation": return .slide
        case "code", "editor", "ide": return .code
        case "document", "doc", "notes": return .document
        case "spreadsheet", "sheet", "table": return .spreadsheet
        case "diagram", "chart", "architecture", "whiteboard", "design": return .diagram
        case "dashboard", "metrics", "analytics": return .dashboard
        case "browser", "web": return .browser
        case "terminal", "console", "cli": return .terminal
        default: return .screen
        }
    }
}

/// How the frame was captured during a meeting.
enum ScreenCaptureSource: String, Codable, Sendable {
    case remoteShare = "remote_share"
    case localShare = "local_share"
    case windowCapture = "window_capture"
    case manual
}

/// User-configured capture policy for meeting screen context.
enum ScreenContextMode: String, Codable, CaseIterable, Sendable {
    case remoteOnly = "remote_only"
    case autoShare = "auto_share"
    case callWindow = "call_window"
    case manual

    static func fromWire(_ raw: String) -> Self {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "remote_only": return .remoteOnly
        case "call_window": return .callWindow
        case "manual": return .manual
        default: return .autoShare
        }
    }
}

/// User-configured Vision LLM enrichment policy.
enum ScreenContextVisualAIMode: String, Codable, CaseIterable, Sendable {
    case off
    case diagrams
    case all

    static func fromWire(_ raw: String) -> Self {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "off": return .off
        case "all": return .all
        default: return .diagrams
        }
    }
}

/// Structured entities extracted from OCR and visual context of a scene.
struct ScreenSceneEntities: Codable, Equatable, Sendable {
    var urls: [String]
    var filesAndTickets: [String]
    var metrics: [String]
    var terms: [String]

    init(
        urls: [String] = [],
        filesAndTickets: [String] = [],
        metrics: [String] = [],
        terms: [String] = []
    ) {
        self.urls = urls
        self.filesAndTickets = filesAndTickets
        self.metrics = metrics
        self.terms = terms
    }
}

/// One deduplicated visual screen scene captured during a meeting.
struct MeetingScreenScene: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var startedAtSeconds: Double
    var endedAtSeconds: Double
    var dwellSeconds: Double
    var presenter: String?
    var captureSource: ScreenCaptureSource
    var appName: String?
    var kind: ScreenSceneKind
    var title: String
    var ocrText: String
    var visualSummary: String?
    var keyPoints: [String]
    var entities: ScreenSceneEntities
    var changeScore: Double
    var frameCount: Int
    var hasThumbnail: Bool

    init(
        id: String = UUID().uuidString.lowercased(),
        startedAtSeconds: Double,
        endedAtSeconds: Double,
        dwellSeconds: Double,
        presenter: String? = nil,
        captureSource: ScreenCaptureSource,
        appName: String? = nil,
        kind: ScreenSceneKind,
        title: String,
        ocrText: String,
        visualSummary: String? = nil,
        keyPoints: [String] = [],
        entities: ScreenSceneEntities = ScreenSceneEntities(),
        changeScore: Double,
        frameCount: Int = 1,
        hasThumbnail: Bool = false
    ) {
        self.id = id
        self.startedAtSeconds = startedAtSeconds
        self.endedAtSeconds = endedAtSeconds
        self.dwellSeconds = dwellSeconds
        self.presenter = presenter
        self.captureSource = captureSource
        self.appName = appName
        self.kind = kind
        self.title = title
        self.ocrText = ocrText
        self.visualSummary = visualSummary
        self.keyPoints = keyPoints
        self.entities = entities
        self.changeScore = changeScore
        self.frameCount = frameCount
        self.hasThumbnail = hasThumbnail
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        startedAtSeconds = try c.decode(Double.self, forKey: .startedAtSeconds)
        endedAtSeconds = try c.decode(Double.self, forKey: .endedAtSeconds)
        dwellSeconds = try c.decode(Double.self, forKey: .dwellSeconds)
        presenter = try c.decodeIfPresent(String.self, forKey: .presenter)
        captureSource = try c.decode(ScreenCaptureSource.self, forKey: .captureSource)
        appName = try c.decodeIfPresent(String.self, forKey: .appName)
        kind = try c.decode(ScreenSceneKind.self, forKey: .kind)
        title = try c.decode(String.self, forKey: .title)
        ocrText = try c.decode(String.self, forKey: .ocrText)
        visualSummary = try c.decodeIfPresent(String.self, forKey: .visualSummary)
        keyPoints = try c.decodeIfPresent([String].self, forKey: .keyPoints) ?? []
        entities = try c.decodeIfPresent(ScreenSceneEntities.self, forKey: .entities) ?? ScreenSceneEntities()
        changeScore = try c.decode(Double.self, forKey: .changeScore)
        frameCount = try c.decode(Int.self, forKey: .frameCount)
        hasThumbnail = try c.decode(Bool.self, forKey: .hasThumbnail)
    }

    func toLivePreview() -> LiveScreenScenePreview {
        let cleanSummary: String?
        if let vis = visualSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !vis.isEmpty {
            cleanSummary = String(vis.prefix(140))
        } else if let kp = keyPoints.first?.trimmingCharacters(in: .whitespacesAndNewlines), !kp.isEmpty {
            cleanSummary = String(kp.prefix(140))
        } else {
            let firstLine = ocrText
                .split(separator: "\n", omittingEmptySubsequences: true)
                .first
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            if let firstLine, !firstLine.isEmpty {
                cleanSummary = String(firstLine.prefix(140))
            } else {
                cleanSummary = nil
            }
        }
        return LiveScreenScenePreview(
            id: id,
            title: title,
            kind: kind,
            presenter: presenter,
            startedAtSeconds: startedAtSeconds,
            summary: cleanSummary
        )
    }
}

/// Compact summary of the latest captured screen scene sent on live meeting snapshots.
struct LiveScreenScenePreview: Codable, Equatable, Sendable {
    var id: String
    var title: String
    var kind: ScreenSceneKind
    var presenter: String?
    var startedAtSeconds: Double
    var summary: String?
}

/// Share state and presenter detected from conferencing window title / accessibility cues.
struct ScreenShareCue: Equatable, Sendable {
    var isSharing: Bool
    var presenter: String?
    var isLocalShare: Bool
    var appName: String
}

/// Normalized OCR text line extracted from Apple Vision.
struct OcrTextLine: Equatable, Sendable {
    var text: String
    var xNorm: Double
    var yNorm: Double
    var heightNorm: Double
}

/// Result of analyzing one settled screen frame.
struct ScreenFrameAnalysis: Equatable, Sendable {
    var kind: ScreenSceneKind
    var title: String
    var ocrText: String
    var keyPoints: [String]
    var entities: ScreenSceneEntities
    var visualComplexity: Double
}

/// Persists and retrieves screen scene PNG thumbnails safely under Application Support.
enum MeetingScreenThumbnailStore {
    static func rootDirectory(appSupportRoot: URL = AppSupportPaths.resonantRoot()) -> URL {
        appSupportRoot.appendingPathComponent("meeting-screens", isDirectory: true)
    }

    static func sanitizedComponent(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(".."),
              !trimmed.contains("/"),
              !trimmed.contains("\\") else {
            return nil
        }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_")
        let filtered = String(trimmed.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        guard !filtered.isEmpty, filtered == trimmed.lowercased() || filtered.count == trimmed.count else {
            return filtered.isEmpty ? nil : filtered
        }
        return filtered
    }

    static func sessionDirectory(
        meetingID: String,
        appSupportRoot: URL = AppSupportPaths.resonantRoot()
    ) -> URL? {
        guard let safeMeeting = sanitizedComponent(meetingID.lowercased()) else { return nil }
        return rootDirectory(appSupportRoot: appSupportRoot)
            .appendingPathComponent(safeMeeting, isDirectory: true)
    }

    static func thumbnailURL(
        meetingID: String,
        sceneID: String,
        appSupportRoot: URL = AppSupportPaths.resonantRoot()
    ) -> URL? {
        guard let sessionDir = sessionDirectory(meetingID: meetingID, appSupportRoot: appSupportRoot),
              let safeScene = sanitizedComponent(sceneID.lowercased()) else {
            return nil
        }
        return sessionDir.appendingPathComponent("\(safeScene).png")
    }

    static func savePNG(
        _ data: Data,
        meetingID: String,
        sceneID: String,
        appSupportRoot: URL = AppSupportPaths.resonantRoot()
    ) -> Bool {
        guard let fileURL = thumbnailURL(meetingID: meetingID, sceneID: sceneID, appSupportRoot: appSupportRoot) else {
            return false
        }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func readDataURL(
        meetingID: String,
        sceneID: String,
        appSupportRoot: URL = AppSupportPaths.resonantRoot()
    ) -> String? {
        guard let fileURL = thumbnailURL(meetingID: meetingID, sceneID: sceneID, appSupportRoot: appSupportRoot),
              FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }
        do {
            let bytes = try Data(contentsOf: fileURL)
            return "data:image/png;base64,\(bytes.base64EncodedString())"
        } catch {
            return nil
        }
    }

    private static func removeItemIfPresent(at url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            return
        }
    }

    static func deleteThumbnail(
        meetingID: String,
        sceneID: String,
        appSupportRoot: URL = AppSupportPaths.resonantRoot()
    ) {
        guard let fileURL = thumbnailURL(meetingID: meetingID, sceneID: sceneID, appSupportRoot: appSupportRoot) else {
            return
        }
        removeItemIfPresent(at: fileURL)
    }

    static func deleteSessionDirectory(
        meetingID: String,
        appSupportRoot: URL = AppSupportPaths.resonantRoot()
    ) {
        guard let dir = sessionDirectory(meetingID: meetingID, appSupportRoot: appSupportRoot) else {
            return
        }
        removeItemIfPresent(at: dir)
    }

    static func clearAll(appSupportRoot: URL = AppSupportPaths.resonantRoot()) {
        removeItemIfPresent(at: rootDirectory(appSupportRoot: appSupportRoot))
    }
}
