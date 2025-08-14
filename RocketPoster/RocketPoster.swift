// RocketPoster.swift — v2.9 (AI Turbomode via OpenAI, JSON Schema, Category Match, Preview, eleganteres UI)
// macOS 13+, Xcode 15+
// Hinweis: In Target > Info: LSUIElement = YES (Menüleisten-App)

import SwiftUI
import Combine
import UniformTypeIdentifiers
import Security
import AppKit
import ImageIO

@main
struct RocketPosterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    var body: some Scene { Settings { EmptyView() } }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let settings = SettingsStore()
    var controller: StatusItemController?
    func applicationDidFinishLaunching(_ notification: Notification) {
        controller = StatusItemController(rootView: AnyView(MenuPanelView().environmentObject(settings)))
    }
}

// MARK: - Status Item / Popover

final class StatusItemController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    init(rootView: AnyView) {
        super.init()
        if let b = statusItem.button {
            b.title = "🚀"
            b.font = .systemFont(ofSize: 14)
            b.action = #selector(togglePopover(_:))
            b.target = self
            b.toolTip = "RocketPoster"
        }
        popover.contentSize = NSSize(width: 760, height: 820)
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = NSHostingController(rootView: rootView)
    }
    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown { popover.performClose(sender) }
        else if let b = statusItem.button { popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY) }
    }
}

// MARK: - Settings & Keychain

enum ImageProvider: String, CaseIterable, Identifiable {
    case none, pixabay, unsplash
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .none: return "Keiner"
        case .pixabay: return "Pixabay"
        case .unsplash: return "Unsplash"
        }
    }
}

final class SettingsStore: ObservableObject {
    // WordPress
    @AppStorage("wp_base_url") var baseURLString: String = ""
    @AppStorage("wp_username") var username: String = ""
    @Published var password: String = ""  // in Keychain

    // Launch
    @AppStorage("launch_at_login") var launchAtLogin: Bool = false { didSet { LaunchAgent.toggle(enabled: launchAtLogin) } }

    // Image provider
    @AppStorage("ai_image_provider") var imageProviderRaw: String = ImageProvider.pixabay.rawValue
    var imageProvider: ImageProvider {
        get { ImageProvider(rawValue: imageProviderRaw) ?? .pixabay }
        set { imageProviderRaw = newValue.rawValue }
    }
    @AppStorage("pixabay_key") var pixabayKey: String = ""
    @AppStorage("unsplash_key") var unsplashKey: String = ""

    // OpenAI
    @AppStorage("openai_api_key") var openAIKey: String = ""
    @AppStorage("openai_model") var openAIModel: String = "gpt-4o-mini"

    // State
    @Published var categories: [WPCategory] = []
    @Published var clientState: ClientState = .idle
    enum ClientState { case idle, connecting, ready, error(String) }

    init() {
        self.password = Keychain.read(service: Keychain.service, account: "wp_app_password") ?? ""
        Task { await loadCategoriesIfPossible() }
    }
    func savePassword() { Keychain.save(service: Keychain.service, account: "wp_app_password", value: password) }

    private func sanitizeBaseURLString(_ s: String) throws -> URL {
        var str = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if !str.contains("://") { str = "https://" + str }
        while str.hasSuffix("/") { str.removeLast() }
        guard let url = URL(string: str) else { throw WPError.misconfigured }
        return url
    }

    @MainActor func loadCategoriesIfPossible() async {
        guard let client = try? makeClient() else { return }
        clientState = .connecting
        do {
            let cats = try await client.fetchAllCategories()
            self.categories = cats.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            clientState = .ready
        } catch { clientState = .error(error.localizedDescription) }
    }

    func makeClient() throws -> WordPressClient {
        let url = try sanitizeBaseURLString(baseURLString)
        return WordPressClient(baseURL: url, username: username, appPassword: password)
    }
}

// MARK: - OpenAI Service (titles, category, image query)

struct AIRunResult: Codable {
    let title: String
    let category_id: Int?
    let image_query: String?
}

final class OpenAIService {
    private let apiKey: String
    private let model: String
    init(apiKey: String, model: String) {
        self.apiKey = apiKey
        self.model = model
    }

    func analyze(text: String, categories: [WPCategory]) async throws -> AIRunResult {
        // Kategorien in (id, name)-Liste serialisieren
        let catList = categories.map { ["id": $0.id, "name": $0.name] }

        // JSON Schema für garantiertes maschinenlesbares Ergebnis
        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "title": ["type": "string", "minLength": 10, "maxLength": 80],
                "category_id": ["type": ["integer", "null"]],
                "image_query": ["type": "string"]
            ],
            "required": ["title"],
            "additionalProperties": false
        ]

        // Prompt
        let sys = """
        Du bist ein sehr präziser Redakteur. Liefere:
        1) Einen sehr knackigen, anziehenden Blog-Titel (max. 70-80 Zeichen, keine Emojis, kein Clickbait, klare Substantive/Verben).
        2) Die beste passende Kategorie-ID aus der Liste (genau eine ID) – oder null, wenn nichts passt.
        3) Eine kurze Bild-Suchphrase (2–5 Wörter), mit der man auf Pixabay/Unsplash ein passendes Foto findet.
        Antworte ausschließlich im JSON-Format gemäß Schema.
        """

        let user = """
        TEXT:
        \(text)

        KATEGORIEN (id, name):
        \(catList)
        """

        // Chat Completions + JSON Schema (Structured Outputs)
        let body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": sys],
                ["role": "user", "content": user]
            ],
            "temperature": 0.5,
            "response_format": [
                "type": "json_schema",
                "json_schema": [
                    "name": "rocketposter_ai",
                    "schema": schema
                ]
            ]
        ]

        let json = try JSONSerialization.data(withJSONObject: body)
        var req = URLRequest(url: URL(string: "https://api.openai.com/v1/chat/completions")!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = json

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw WPError.http("Kein HTTP-Antwortkopf") }
        guard (200...299).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw WPError.http(msg)
        }

        // Chat-Antwort → JSON String → dekodieren
        struct ChatRes: Decodable {
            struct Choice: Decodable { struct Message: Decodable { let content: String }; let message: Message }
            let choices: [Choice]
        }
        let res = try JSONDecoder().decode(ChatRes.self, from: data)
        guard let content = res.choices.first?.message.content.data(using: .utf8) else {
            throw WPError.http("Leere AI-Antwort")
        }
        return try JSONDecoder().decode(AIRunResult.self, from: content)
    }
}

// MARK: - Image Manager (missing piece)

struct ImageManagerSheet: View {
    @Environment(\.dismiss) var dismiss
    @Binding var images: [String]
    var onRemove: (String) -> Void

    /// Findet alle src-URLs aus <img ...> Tags (unterstützt " und ')
    static func findImageSources(in html: String) -> [String] {
        let pattern = "<img[^>]*src\\s*=\\s*([\"'])(.*?)\\1[^>]*>"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let ns = html as NSString
        let matches = re.matches(in: html, options: [], range: NSRange(location: 0, length: ns.length))
        return matches.compactMap { m in
            guard m.numberOfRanges >= 3 else { return nil }
            return ns.substring(with: m.range(at: 2))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Bilder im Beitrag").font(.headline)
                Spacer()
                Button("Schließen") { dismiss() }
            }
            if images.isEmpty {
                Text("Keine Bilder im Inhalt.")
                    .foregroundStyle(.secondary)
            } else {
                List {
                    ForEach(images, id: \.self) { src in
                        HStack {
                            Text(src)
                                .font(.callout)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button(role: .destructive) {
                                onRemove(src)
                                if let i = images.firstIndex(of: src) { images.remove(at: i) }
                            } label: {
                                Label("Entfernen", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
        .padding()
        .frame(minWidth: 480, minHeight: 360)
    }
}



// MARK: - UI

struct MenuPanelView: View {
    @EnvironmentObject var settings: SettingsStore
    @State private var previewAttributionHTML: String? = nil


    // Modes
    @State private var aiMode = true

    // Manual fields
    @State private var title = ""
    @State private var bodyHTML = ""
    @State private var selectedCategoryID: Int? = nil
    @State private var featuredImageLocalURL: URL? = nil
    @State private var featuredMediaID: Int? = nil

    // AI input
    @State private var aiInputText = ""

    @State private var isPosting = false
    @State private var statusMessage = ""
    @FocusState private var bodyFocused: Bool

    @State private var postStatus = "draft" // "draft", "pending", "publish"
    @State private var editingPostID: Int? = nil

    @State private var posts: [WPPost] = []
    @State private var postsPage = 1
    @State private var loadingPosts = false

    @State private var showImagesSheet = false
    @State private var imagesInBody: [String] = []

    // Preview
    @State private var showPreview = false
    @State private var previewTitle = ""
    @State private var previewCategoryID: Int? = nil
    @State private var previewHTML = ""
    @State private var previewFeaturedLocal: URL? = nil

    // Settings sheet toggle
    @State private var showSettings = false

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color.indigo.opacity(0.35), Color.clear], startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea()
            RoundedRectangle(cornerRadius: 22).fill(.ultraThinMaterial).padding(12)

            VStack(alignment: .leading, spacing: 12) {
                header
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if aiMode { aiComposer } else { manualComposer }
                        recentPosts
                    }
                    .padding(.bottom, 8)
                }
                .frame(maxHeight: .infinity)
                Divider().opacity(0.4)
                footer
            }
            .padding(18)
        }
        .sheet(isPresented: $showPreview) {
            PreviewSheet(
                title: $previewTitle,
                categoryID: $previewCategoryID,
                categories: settings.categories,
                html: $previewHTML,
                featuredLocal: $previewFeaturedLocal,
                onConfirm: { Task { await confirmPostFromPreview() } },
                onCancel: { showPreview = false }
            )
            .frame(minWidth: 720, minHeight: 640)
        }
        
        
        
        
        .sheet(isPresented: $showImagesSheet, onDismiss: { refreshImagesList() }) {
            ImageManagerSheet(images: $imagesInBody, onRemove: { src in removeImageFromBody(src: src) })
                .frame(minWidth: 480, minHeight: 360)
        }
        .onAppear {
            Task { await loadPosts() }
            refreshImagesList()
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("🚀 RocketPoster").font(.title3.weight(.bold))
            Text("·").foregroundStyle(.secondary)
            Picker("", selection: $aiMode) {
                Text("AI Turbomode").tag(true)
                Text("Manuell").tag(false)
            }
            .pickerStyle(.segmented)
            .frame(width: 240)

            if let id = editingPostID { Text("· Bearbeite #\(id)").font(.callout).foregroundStyle(.secondary) }
            else { Text("· Neuer Beitrag").font(.callout).foregroundStyle(.secondary) }

            Spacer()
            Menu {
                Button("Kategorien neu laden", action: reloadCategories)
                Toggle(isOn: $settings.launchAtLogin) { Text("Beim Anmelden starten") }
                Divider()
                Button("Einstellungen", action: { showSettings.toggle() })
                Divider()
                Button("Beenden", role: .destructive) { NSApp.terminate(nil) }
            } label: { Image(systemName: "ellipsis.circle") }
        }
    }

    // MARK: - AI Composer

    private var aiComposer: some View {
        VStack(alignment: .leading, spacing: 12) {
            if showSettings { SettingsView() }

            card {
                Text("AI Turbomode").font(.headline)
                TextEditor(text: $aiInputText)
                    .font(.body)
                    .frame(minHeight: 220)
                    .scrollContentBackground(.hidden)
                    .background(.thinMaterial)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
                    .padding(.top, 2)
                    .overlay(alignment: .topLeading) {
                        if aiInputText.isEmpty {
                            Text("Füge hier deinen kompletten Artikeltext ein …")
                                .foregroundStyle(.secondary)
                                .padding(.top, 8).padding(.leading, 6)
                        }
                    }

                HStack {
                    Text("Status").font(.callout); Spacer()
                    Picker("Status", selection: $postStatus) {
                        Text("Entwurf").tag("draft"); Text("Zur Prüfung").tag("pending"); Text("Veröffentlicht").tag("publish")
                    }.pickerStyle(.segmented).frame(width: 280)
                }

                HStack(spacing: 8) {
                    Button {
                        Task { await aiPreparePreview() }
                    } label: { Label("Magie vorbereiten", systemImage: "wand.and.stars") }
                    .buttonStyle(.borderedProminent)
                    .tint(.indigo)
                    .disabled(aiInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if settings.openAIKey.isEmpty {
                        Text("OpenAI-API-Key in den Einstellungen eintragen, sonst kein AI-Titel/Kategorie.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
        }
    }

    // MARK: - Manual Composer

    @State private var composeAsMarkdown = true

    
    private var manualComposer: some View {
        VStack(alignment: .leading, spacing: 12) {
            if showSettings { SettingsView() }

            card {
                TextField("Titel", text: $title).textFieldStyle(.roundedBorder)
                HStack {
                    Text("Status").font(.callout); Spacer()
                    Picker("Status", selection: $postStatus) {
                        Text("Entwurf").tag("draft"); Text("Zur Prüfung").tag("pending"); Text("Veröffentlicht").tag("publish")
                    }.pickerStyle(.segmented).frame(width: 280)
                }
            }
            card {
                HStack(spacing: 8) {
                    Text("Kategorie").font(.callout); Spacer()
                    if case .connecting = settings.clientState { ProgressView().controlSize(.small) }
                    Picker("Kategorie", selection: $selectedCategoryID) {
                        Text("– Keine –").tag(Int?.none)
                        ForEach(settings.categories) { cat in Text(cat.name).tag(Int?.some(cat.id)) }
                    }.pickerStyle(.menu).frame(maxWidth: 260)
                    Button { reloadCategories() } label: { Image(systemName: "arrow.clockwise") }
                }
            }
            card {
                HStack(spacing: 8) {
                    Text("Beitragsbild").font(.callout); Spacer()
                    if let url = featuredImageLocalURL { Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).font(.caption) }
                    else if let id = featuredMediaID { Text("Vorhanden: #\(id)").font(.caption) }
                    Button { pickFeaturedImage() } label: { Label("Wählen…", systemImage: "photo") }
                    if featuredImageLocalURL != nil || featuredMediaID != nil {
                        Button(role: .destructive) { featuredImageLocalURL = nil; featuredMediaID = nil } label: { Label("Entfernen", systemImage: "trash") }
                    }
                }
            }
            card {
                VStack(alignment: .leading, spacing: 6) {
                    HStack { Text("Inhalt").font(.callout); Spacer()
                        Button { refreshImagesList(); showImagesSheet = true } label: { Label("Bilder im Inhalt…", systemImage: "photo.stack") }.buttonStyle(.bordered)
                    }
                    HStack(spacing: 8) {
                        Toggle("Markdown", isOn: $composeAsMarkdown).toggleStyle(.switch)
                        Button("B") { bodyHTML += "**fetter Text**" }
                            .help("Fett: **Text**").buttonStyle(.bordered)
                        Button("Link") { bodyHTML += "[Linktext](https://example.com)" }
                            .help("Link: [Text](URL)").buttonStyle(.bordered)
                        Button("Absatz") { bodyHTML += "\n\n" }
                            .help("Absatz: Leerzeile").buttonStyle(.bordered)
                        Button { Task { await insertImageIntoBody() } } label: { Label("Bild einfügen…", systemImage: "photo.badge.plus") }
                    }

                    ZstackTextEditor(text: $bodyHTML, placeholder: "<p>Schreibe hier deinen HTML-Text…</p>")
                        .focused($bodyFocused)
                        .onDrop(of: [UTType.fileURL.identifier], isTargeted: nil) { providers in handleDrops(providers: providers) }
                }
            }
        }
    }

    private var recentPosts: some View {
        card {
            HStack {
                Text("Letzte Beiträge").font(.headline); Spacer()
                Button { Task { await loadPosts(page: max(1, postsPage - 1)) } } label: { Image(systemName: "chevron.left") }.disabled(postsPage <= 1)
                Text("Seite \(postsPage)").font(.footnote).foregroundStyle(.secondary)
                Button { Task { await loadPosts(page: postsPage + 1) } } label: { Image(systemName: "chevron.right") }
            }
            if loadingPosts { ProgressView().padding(.vertical, 8) }
            else if posts.isEmpty { Text("Keine Beiträge gefunden.").foregroundStyle(.secondary) }
            else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(posts) { p in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.title.rendered.isEmpty ? "(ohne Titel)" : p.title.rendered).font(.body).lineLimit(1)
                                Text("#\(p.id) · \(p.status) · \(p.date.prefix(10))").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(); Button("Bearbeiten") { Task { await loadForEdit(id: p.id) } }.buttonStyle(.bordered)
                        }
                        Divider().opacity(0.2)
                    }
                }.padding(.top, 4)
            }
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) { content() }
            .padding(14).background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 16)).shadow(radius: 5, y: 2)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if isPosting { ProgressView().controlSize(.small) }
            Text(statusMessage).font(.footnote).foregroundStyle(.secondary)
            Spacer()

            Button(role: .cancel) { resetForm() } label: { Label("Abbrechen", systemImage: "xmark") }
                .buttonStyle(.bordered).keyboardShortcut(.cancelAction)

            Button {
                Task {
                    if aiMode { await aiPreparePreview() } else { await savePost() }
                }
            } label: { Label(aiMode ? "Posten (Vorschau)" : "Speichern", systemImage: aiMode ? "paperplane" : "tray.and.arrow.down") }
            .buttonStyle(.borderedProminent).tint(.indigo)
            .keyboardShortcut(aiMode ? .init("p") : .init("s"), modifiers: [.command])
            .disabled(isPosting || (aiMode ? aiInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : (title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || bodyHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)))
        }
    }

    // MARK: - Actions

    private func reloadCategories() { Task { await settings.loadCategoriesIfPossible() } }

    private func resetForm() {
        editingPostID = nil; title=""; bodyHTML=""; selectedCategoryID=nil
        featuredImageLocalURL=nil; featuredMediaID=nil; postStatus="draft"
        aiInputText = ""
        statusMessage="Verworfen."
    }

    private func pickFeaturedImage() {
        let p = NSOpenPanel(); p.allowedContentTypes = [.image, .item]; p.allowsMultipleSelection=false; p.canChooseDirectories=false
        if p.runModal() == .OK, let url = p.url { featuredImageLocalURL = url }
    }

    private func refreshImagesList() { imagesInBody = ImageManagerSheet.findImageSources(in: bodyHTML) }

    private func removeImageFromBody(src: String) {
        let esc = NSRegularExpression.escapedPattern(for: src)
        let pattern = "<img[^>]*src\\s*=\\s*\"\(esc)\"[^>]*>"
        if let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
            let range = NSRange(location: 0, length: (bodyHTML as NSString).length)
            bodyHTML = re.stringByReplacingMatches(in: bodyHTML, options: [], range: range, withTemplate: "")
        }
        refreshImagesList()
    }

    // MARK: - AI prep + Preview

    private func aiPreparePreview() async {
        guard !aiInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        isPosting = true; statusMessage = "AI analysiert…"; defer { isPosting = false }

        // 1) Body-HTML aus Plaintext
        let html = plainToHTML(aiInputText)

        var generatedTitle = "Neuer Beitrag"
        var pickedCategoryID: Int? = nil
        var imageQuery: String? = nil

        if !settings.openAIKey.isEmpty {
            do {
                let ai = OpenAIService(apiKey: settings.openAIKey, model: settings.openAIModel)
                let result = try await ai.analyze(text: aiInputText, categories: settings.categories)
                generatedTitle = result.title.trimmingCharacters(in: .whitespacesAndNewlines)
                pickedCategoryID = result.category_id
                imageQuery = result.image_query?.trimmingCharacters(in: .whitespacesAndNewlines)
                statusMessage = "AI-Vorschläge bereit."
            } catch {
                statusMessage = "AI-Fehler: \(error.localizedDescription). Nutze lokale Heuristiken."
                generatedTitle = aiGenerateTitle(from: aiInputText)
                pickedCategoryID = aiPickCategory(for: aiInputText, available: settings.categories)
            }
        } else {
            // Fallback: lokal
            generatedTitle = aiGenerateTitle(from: aiInputText)
            pickedCategoryID = aiPickCategory(for: aiInputText, available: settings.categories)
        }

        // 2) Bild suchen (optional) + Attribution
        var localFeatured: URL? = nil
        var attribution: String? = nil
        if let result = try? await aiFindCoverImage(for: aiInputText, overrideQuery: imageQuery) {
            localFeatured = result.localURL
            attribution = result.attributionHTML
        }

        // 3) Preview füllen
        await MainActor.run {
            previewTitle = generatedTitle
            previewCategoryID = pickedCategoryID
            previewHTML = html
            previewFeaturedLocal = localFeatured
            previewAttributionHTML = attribution
            showPreview = true
        }

    }

    private func confirmPostFromPreview() async {
        title = previewTitle
        var html = previewHTML
        if let credit = previewAttributionHTML, !credit.isEmpty {
            html += "<br><br><br>" + credit
        }
        bodyHTML = html
        selectedCategoryID = previewCategoryID
        featuredImageLocalURL = previewFeaturedLocal
        showPreview = false
        await savePost()
    }


    // MARK: - Local AI helpers (Fallback)

    private func aiGenerateTitle(from text: String) -> String {
        if let heading = text.components(separatedBy: .newlines).first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }) {
            return heading.trimmingCharacters(in: CharacterSet(charactersIn: "# ")).trimmingCharacters(in: .whitespaces)
        }
        if let period = text.firstIndex(where: { ".!?".contains($0) }) {
            let s = String(text[..<text.index(after: period)]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { return clamp(s, max: 80) }
        }
        let keywords = aiTopKeywords(from: text, max: 5)
        if !keywords.isEmpty {
            let core = keywords.prefix(3).joined(separator: " · ")
            return clamp(core.capitalized, max: 80)
        }
        return clamp(text.prefix(80).trimmingCharacters(in: .whitespacesAndNewlines), max: 80)
    }

    private func aiTopKeywords(from text: String, max: Int) -> [String] {
        let tagger = NSLinguisticTagger(tagSchemes: [.nameTypeOrLexicalClass, .lemma], options: 0)
        tagger.string = text
        var bag: [String:Int] = [:]
        let range = NSRange(location: 0, length: (text as NSString).length)
        let opts: NSLinguisticTagger.Options = [.omitPunctuation, .omitWhitespace, .joinNames]
        tagger.enumerateTags(in: range, unit: .word, scheme: .nameTypeOrLexicalClass, options: opts) { tag, tokenRange, _ in
            guard let tag = tag else { return }
            let token = (text as NSString).substring(with: tokenRange).lowercased()
            switch tag {
            case .noun, .personalName, .placeName, .organizationName:
                if token.count >= 3 { bag[token, default: 0] += 1 }
            default: break
            }
        }
        return bag.sorted(by: { $0.value > $1.value }).map(\.key).filter { !$0.hasPrefix("http") }.prefix(max).map { String($0) }
    }

    private func aiPickCategory(for text: String, available: [WPCategory]) -> Int? {
        guard !available.isEmpty else { return nil }
        let lower = text.lowercased()
        var best: (id: Int, score: Int)? = nil
        for c in available {
            let name = c.name.lowercased()
            let count = lower.components(separatedBy: name).count - 1
            if count > 0 { if best == nil || count > best!.score { best = (c.id, count) } }
        }
        if let b = best { return b.id }
        let kws = Set(aiTopKeywords(from: text, max: 8))
        if let candidate = available.max(by: { overlapScore(kws, $0.name) < overlapScore(kws, $1.name) }) {
            let score = overlapScore(kws, candidate.name)
            return score > 0 ? candidate.id : nil
        }
        return nil
    }

    private func overlapScore(_ kws: Set<String>, _ name: String) -> Int {
        let parts = name.lowercased().split(separator: " ").map(String.init)
        return parts.reduce(0) { $0 + (kws.contains($1) ? 1 : 0) }
    }

    private func plainToHTML(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let paras = trimmed.components(separatedBy: "\n\n").map { "<p>" + $0.replacingOccurrences(of: "\n", with: "<br>") + "</p>" }.joined(separator: "\n")
        return paras
    }

    private func clamp<S: StringProtocol>(_ s: S, max: Int) -> String {
        if s.count <= max { return String(s) }
        let idx = s.index(s.startIndex, offsetBy: max)
        return String(s[..<idx]) + "…"
    }

    // MARK: - Cover Image (Pixabay / Unsplash)

    private func aiFindCoverImage(for text: String, overrideQuery: String? = nil) async throws -> CoverImageResult? {
        let query = overrideQuery ?? {
            let keywords = aiTopKeywords(from: text, max: 4)
            return keywords.isEmpty ? nil : keywords.joined(separator: " ")
        }()
        guard let q = query, !q.isEmpty else { return nil }

        switch settings.imageProvider {
        case .none:
            return nil
        case .pixabay:
            guard !settings.pixabayKey.isEmpty else { return nil }
            if let hit = try await searchPixabayHit(query: q, apiKey: settings.pixabayKey),
               let remote = URL(string: hit.largeImageURL.isEmpty ? hit.webformatURL : hit.largeImageURL) {
                let local = try await downloadTemp(from: remote)
                return CoverImageResult(localURL: local, attributionHTML: attributionHTML_pixabay(hit: hit))
            }
        case .unsplash:
            guard !settings.unsplashKey.isEmpty else { return nil }
            if let photo = try await searchUnsplashPhoto(query: q, accessKey: settings.unsplashKey),
               let remote = URL(string: photo.urls.regular) {
                let local = try await downloadTemp(from: remote)
                return CoverImageResult(localURL: local, attributionHTML: attributionHTML_unsplash(photo: photo))
            }
        }
        return nil
    }

    private struct CoverImageResult {
        let localURL: URL
        let attributionHTML: String?   // fertiger Hinweis-Block als HTML
    }
    // Pixabay
    struct PixabayHit: Codable {
        let largeImageURL: String
        let webformatURL: String
        let likes: Int
        let user: String
        let pageURL: String
    }
    struct PixabayResponse: Codable { let hits: [PixabayHit] }

    // Unsplash
    struct UnsplashUserLinks: Codable { let html: String? }
    struct UnsplashUser: Codable { let name: String?; let links: UnsplashUserLinks? }
    struct UnsplashURLs: Codable { let regular: String; let full: String? }
    struct UnsplashLinks: Codable { let html: String? }             // Fotoseite
    struct UnsplashPhoto: Codable { let urls: UnsplashURLs; let likes: Int?; let user: UnsplashUser?; let links: UnsplashLinks? }
    struct UnsplashResponse: Codable { let results: [UnsplashPhoto] }


    private func searchPixabayHit(query: String, apiKey: String) async throws -> PixabayHit? {
        var comps = URLComponents(string: "https://pixabay.com/api/")!
        comps.queryItems = [
            .init(name: "key", value: apiKey),
            .init(name: "q", value: query),
            .init(name: "image_type", value: "photo"),
            .init(name: "per_page", value: "30"),
            .init(name: "safesearch", value: "true"),
            .init(name: "orientation", value: "horizontal")
        ]
        let (data, resp) = try await URLSession.shared.data(from: comps.url!)
        try WordPressClient.throwIfBad(resp, data)
        let res = try JSONDecoder().decode(PixabayResponse.self, from: data)
        return res.hits.sorted(by: { $0.likes > $1.likes }).first
    }

    private func searchUnsplashPhoto(query: String, accessKey: String) async throws -> UnsplashPhoto? {
        var comps = URLComponents(string: "https://api.unsplash.com/search/photos")!
        comps.queryItems = [
            .init(name: "query", value: query),
            .init(name: "per_page", value: "30"),
            .init(name: "orientation", value: "landscape"),
            .init(name: "client_id", value: accessKey)
        ]
        var req = URLRequest(url: comps.url!)
        req.setValue("RocketPoster/2.9 (macOS)", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        try WordPressClient.throwIfBad(resp, data)
        let res = try JSONDecoder().decode(UnsplashResponse.self, from: data)
        return res.results.sorted(by: { ($0.likes ?? 0) > ($1.likes ?? 0) }).first
    }


    private func downloadTemp(from remote: URL) async throws -> URL {
        var req = URLRequest(url: remote)
        req.setValue("RocketPoster/2.9 (macOS)", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw WPError.http("Bild-Download fehlgeschlagen")
        }
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("rp-cover-\(UUID().uuidString).jpg")
        try data.write(to: tmp)
        return tmp
    }
    private func attributionHTML_pixabay(hit: PixabayHit) -> String {
        // Pixabay-Lizenz erlaubt schnelles Credit-Statement (freiwillig)
        """
        <p style="font-size:12px;color:#666">
        Bild: <a href="\(hit.pageURL)" target="_blank" rel="noopener">\(escapeHTML(hit.user))</a> via <a href="https://pixabay.com/" target="_blank" rel="noopener">Pixabay</a> · Pixabay License
        </p>
        """
    }
    private func attributionHTML_unsplash(photo: UnsplashPhoto) -> String {
        let userName = escapeHTML(photo.user?.name ?? "Unsplash Creator")
        let userLink = photo.user?.links?.html ?? "https://unsplash.com/"
        let photoLink = photo.links?.html ?? "https://unsplash.com/"
        // Empfohlene Unsplash-Credits
        return """
        <p style="font-size:12px;color:#666">
        Foto von <a href="\(userLink)" target="_blank" rel="noopener">\(userName)</a> auf <a href="\(photoLink)" target="_blank" rel="noopener">Unsplash</a>
        </p>
        """
    }
    private func escapeHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "\"", with: "&quot;")
         .replacingOccurrences(of: "'", with: "&#39;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
    }


    // MARK: - Drag & Drop Uploads

    private func handleDrops(providers: [NSItemProvider]) -> Bool {
        Task { @MainActor in
            guard let client = try? settings.makeClient() else { statusMessage = "Bitte Einstellungen prüfen."; return }
            let wanted = [UTType.image.identifier, UTType.fileURL.identifier]
            for pr in providers where wanted.contains(where: { pr.hasItemConformingToTypeIdentifier($0) }) {
                do {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                        pr.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { url, error in
                            if let error = error { return cont.resume(throwing: error) }
                            guard let url = url else { return cont.resume(throwing: NSError(domain: "Drop", code: -1)) }
                            let didAccess = url.startAccessingSecurityScopedResource()
                            defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
                            do {
                                let ext = url.pathExtension.isEmpty ? "jpg" : url.pathExtension
                                let tempURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("rp-\(UUID().uuidString).\(ext)")
                                try FileManager.default.copyItem(at: url, to: tempURL)
                                Task { @MainActor in
                                    do {
                                        let uploadURL = try convertIfUnsupported(url: tempURL)
                                        let media = try await client.uploadMedia(fileURL: uploadURL, title: uploadURL.lastPathComponent)
                                        let src = media.sourceURL.absoluteString
                                        let alt = htmlEscape(media.title ?? "")
                                        bodyHTML += "<p><img src=\"\(src)\" alt=\"\(alt)\"></p>\n"
                                        statusMessage = "Bild hochgeladen: \(uploadURL.lastPathComponent)"
                                        refreshImagesList()
                                        cont.resume()
                                    } catch { cont.resume(throwing: error) }
                                }
                            } catch { cont.resume(throwing: error) }
                        }
                    }
                } catch {
                    statusMessage = "Fehler beim Bild-Upload: \(error.localizedDescription)"
                }
            }
        }
        return true
    }

    // MARK: - Save / Load

    private func savePost() async {
        isPosting = true; statusMessage = editingPostID == nil ? "Speichere…" : "Aktualisiere…"
        defer { isPosting = false }
        do {
            let client = try settings.makeClient()
            var featuredID: Int? = featuredMediaID
            if let local = featuredImageLocalURL {
                let converted = try convertIfUnsupported(url: local)
                let media = try await client.uploadMedia(fileURL: converted, title: title + " – Beitragsbild")
                featuredID = media.id; featuredMediaID = media.id
            }
            let contentToSend = composeAsMarkdown ? markdownToHTML(bodyHTML) : bodyHTML
            let catIDs = selectedCategoryID.map { [$0] } ?? []
            if let id = editingPostID {
                let post = try await client.updatePost(id: id, title: title, contentHTML: bodyHTML, categoryIDs: catIDs, featuredMediaID: featuredID, status: postStatus)
                statusMessage = "Aktualisiert: #\(post.id)"
            } else {
                let post = try await client.createPost(title: title, contentHTML: bodyHTML, categoryIDs: catIDs, featuredMediaID: featuredID, status: postStatus)
                statusMessage = "Gespeichert: #\(post.id)"; editingPostID = post.id
            }
            Task { await loadPosts(page: postsPage) }
        } catch { statusMessage = "Fehler: \(error.localizedDescription)" }
    }

    private func loadForEdit(id: Int) async {
        do {
            let client = try settings.makeClient()
            let p = try await client.fetchPost(id: id)
            editingPostID = p.id; title = p.title.rendered; bodyHTML = p.content.rendered
            selectedCategoryID = p.categories.first; featuredMediaID = p.featured_media; featuredImageLocalURL=nil; postStatus = p.status
            statusMessage = "Post #\(id) geladen."; refreshImagesList()
        } catch { statusMessage = "Fehler beim Laden: \(error.localizedDescription)" }
    }

    
    private func insertImageIntoBody() async {
        do {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.image, .item]
            panel.allowsMultipleSelection = false
            if panel.runModal() == .OK, let url = panel.url {
                let client = try settings.makeClient()
                let converted = try convertIfUnsupported(url: url)
                let media = try await client.uploadMedia(fileURL: converted, title: url.lastPathComponent)
                let src = media.sourceURL.absoluteString
                let alt = htmlEscape(media.title ?? "")
                bodyHTML += "\n\n<p><img src=\"\(src)\" alt=\"\(alt)\"></p>\n"
                statusMessage = "Bild in den Inhalt eingefügt."
                refreshImagesList()
            }
        } catch {
            statusMessage = "Bild einfügen fehlgeschlagen: \(error.localizedDescription)"
        }
    }

    
    
    private func convertIfUnsupported(url: URL) throws -> URL {
        var isJPEGorPNG = false
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let type = CGImageSourceGetType(src) as String? {
            if type == UTType.jpeg.identifier || type == UTType.png.identifier {
                isJPEGorPNG = true
            }
        }
        if isJPEGorPNG { return url }
        guard let nsimg = NSImage(contentsOf: url) else { return url }
        guard let tiff = nsimg.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9]) else { return url }
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("rp-\(UUID().uuidString).jpg")
        try jpeg.write(to: tmp); return tmp
    }

    private func loadPosts(page: Int = 1) async {
        loadingPosts = true; defer { loadingPosts = false }
        do { let client = try settings.makeClient(); let list = try await client.fetchPosts(page: page, perPage: 10)
            await MainActor.run { posts = list; postsPage = page }
        } catch { await MainActor.run { statusMessage = "Fehler bei Beitragsliste: \(error.localizedDescription)" } }
    }

    // Helpers
    private func htmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "\"", with: "&quot;")
         .replacingOccurrences(of: "'", with: "&#39;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
    }
}

// Kleine Hilfs-View für Placeholder in TextEditor

struct ZstackTextEditor: View {
    @Binding var text: String
    var placeholder: String
    var body: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $text)
                .font(.body)
                .frame(minHeight: 240)
                .scrollContentBackground(.hidden)
                .background(.thinMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
            if text.isEmpty {
                Text(placeholder).foregroundStyle(.secondary).padding(.top, 8).padding(.leading, 6)
            }
        }
    }
}

// MARK: - Preview Sheet

struct PreviewSheet: View {
    @Binding var title: String
    @Binding var categoryID: Int?
    let categories: [WPCategory]
    @Binding var html: String
    @Binding var featuredLocal: URL?
    var onConfirm: () -> Void
    var onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Vorschau").font(.title3.bold())
                Spacer()
                Button("Abbrechen", role: .cancel) { onCancel() }
                Button { onConfirm() } label: { Label("Jetzt posten", systemImage: "paperplane") }
                    .buttonStyle(.borderedProminent).tint(.indigo)
            }
            Divider()
            VStack(spacing: 12) {
                HStack(spacing: 12) {
                    TextField("Titel", text: $title).textFieldStyle(.roundedBorder)
                    Picker("Kategorie", selection: $categoryID) {
                        Text("– Keine –").tag(Int?.none)
                        ForEach(categories) { c in Text(c.name).tag(Int?.some(c.id)) }
                    }.pickerStyle(.menu).frame(width: 260)
                }
                if let url = featuredLocal {
                    HStack {
                        Image(nsImage: NSImage(contentsOf: url) ?? NSImage())
                            .resizable().scaledToFill()
                            .frame(height: 180)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
                        Spacer()
                        VStack(alignment: .leading) {
                            Text(url.lastPathComponent).font(.caption).foregroundStyle(.secondary)
                            Button(role: .destructive) { featuredLocal = nil } label: { Label("Beitragsbild entfernen", systemImage: "trash") }
                        }
                    }
                } else {
                    Text("Kein Beitragsbild ausgewählt.").foregroundStyle(.secondary)
                }
                TextEditor(text: $html)
                    .font(.body)
                    .frame(minHeight: 260)
                    .scrollContentBackground(.hidden)
                    .background(.thinMaterial)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
            }
        }
        .padding(18)
    }
}

// MARK: - Settings

struct SettingsView: View {
    @EnvironmentObject var settings: SettingsStore
    @State private var tempURL = ""; @State private var tempUser = ""; @State private var tempPass = ""
    @State private var provider: ImageProvider = .pixabay
    @State private var pixabayKey = ""; @State private var unsplashKey = ""
    @State private var openAIKey = ""; @State private var openAIModel = "gpt-4o-mini"

    var body: some View {
        card {
            Text("Einstellungen").font(.headline)
            TextField("WordPress Basis-URL (z.B. https://www.bornholz.com)", text: $tempURL).textFieldStyle(.roundedBorder)
            TextField("Benutzername", text: $tempUser).textFieldStyle(.roundedBorder)
            SecureField("Application Password", text: $tempPass).textFieldStyle(.roundedBorder)
            Toggle("Beim Anmelden starten", isOn: $settings.launchAtLogin)

            Divider().opacity(0.5)

            Text("Bildanbieter (für AI Turbomode)").font(.subheadline.bold())
            Picker("Bildanbieter", selection: $provider) {
                ForEach(ImageProvider.allCases) { p in Text(p.displayName).tag(p) }
            }.pickerStyle(.segmented).frame(width: 320)
            HStack {
                TextField("Pixabay API Key", text: $pixabayKey).textFieldStyle(.roundedBorder)
                TextField("Unsplash Access Key", text: $unsplashKey).textFieldStyle(.roundedBorder)
            }

            Divider().opacity(0.5)

            Text("OpenAI (Titel & Kategorie)").font(.subheadline.bold())
            SecureField("OpenAI API Key", text: $openAIKey).textFieldStyle(.roundedBorder)
            TextField("OpenAI Modell (z. B. gpt-4o-mini)", text: $openAIModel).textFieldStyle(.roundedBorder)
            Text("Hinweis: Beim AI-Turbomode werden Text & Kategorienamen an OpenAI gesendet.").font(.footnote).foregroundStyle(.secondary)

            HStack { Spacer()
                Button(action: save) { Label("Speichern", systemImage: "checkmark.circle.fill") }
                    .buttonStyle(.borderedProminent)
            }
        }
        .onAppear {
            tempURL = settings.baseURLString; tempUser = settings.username; tempPass = settings.password
            provider = settings.imageProvider
            pixabayKey = settings.pixabayKey; unsplashKey = settings.unsplashKey
            openAIKey = settings.openAIKey; openAIModel = settings.openAIModel
        }
    }

    private func save() {
        settings.baseURLString = tempURL.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.username = tempUser.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.password = tempPass; settings.savePassword()
        settings.imageProvider = provider
        settings.pixabayKey = pixabayKey.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.unsplashKey = unsplashKey.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.openAIKey = openAIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.openAIModel = openAIModel.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { await settings.loadCategoriesIfPossible() }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) { content() }
            .padding(12).background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 14)).shadow(radius: 4, y: 2)
    }
}

// MARK: - WP Models & Client

struct WPCategory: Codable, Identifiable { let id: Int; let name: String }
struct WPPost: Codable, Identifiable {
    let id: Int; let date: String; let status: String; let title: Rendered; let content: Rendered; let categories: [Int]; let featured_media: Int?
    struct Rendered: Codable { let rendered: String }
}
struct WPMediaResponse: Codable { let id: Int; let source_url: URL; let title: Title; struct Title: Codable { let rendered: String } }
struct WPPostResponse: Codable { let id: Int; let link: URL }

final class WordPressClient {
    let baseURL: URL
    let authHeader: String
    init(baseURL: URL, username: String, appPassword: String) {
        self.baseURL = baseURL
        let token = Data("\(username):\(appPassword)".utf8).base64EncodedString()
        self.authHeader = "Basic \(token)"
    }

    private var apiBase: URL {
        baseURL
            .appendingPathComponent("wp-json")
            .appendingPathComponent("wp")
            .appendingPathComponent("v2")
    }

    func fetchAllCategories() async throws -> [WPCategory] {
        var result: [WPCategory] = []; var page = 1
        while true {
            let catsURL = apiBase.appendingPathComponent("categories")
            var c = URLComponents(url: catsURL, resolvingAgainstBaseURL: false)!
            c.queryItems = [
                .init(name:"per_page", value:"100"),
                .init(name:"page", value:"\(page)"),
                .init(name:"orderby", value:"name"),
                .init(name:"order", value:"asc"),
                .init(name:"hide_empty", value:"false")
            ]
            var req = URLRequest(url: c.url!)
            req.setValue(authHeader, forHTTPHeaderField: "Authorization")
            req.setValue("RocketPoster/2.9 (macOS)", forHTTPHeaderField: "User-Agent")
            let (data, resp) = try await URLSession.shared.data(for: req); try WordPressClient.throwIfBad(resp, data)
            let cats = try JSONDecoder().decode([WPCategory].self, from: data)
            if cats.isEmpty { break }
            result.append(contentsOf: cats); page += 1
        }
        var seen = Set<Int>(); return result.filter { seen.insert($0.id).inserted }
    }

    func fetchPosts(page: Int = 1, perPage: Int = 10) async throws -> [WPPost] {
        let postsURL = apiBase.appendingPathComponent("posts")
        var c = URLComponents(url: postsURL, resolvingAgainstBaseURL: false)!
        c.queryItems = [
            .init(name:"per_page", value:"\(perPage)"),
            .init(name:"page", value:"\(page)"),
            .init(name:"_fields", value:"id,date,status,title,content,categories,featured_media")
        ]
        var req = URLRequest(url: c.url!)
        req.setValue(authHeader, forHTTPHeaderField: "Authorization")
        req.setValue("RocketPoster/2.9 (macOS)", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req); try WordPressClient.throwIfBad(resp, data)
        return try JSONDecoder().decode([WPPost].self, from: data)
    }

    func fetchPost(id: Int) async throws -> WPPost {
        let url = apiBase.appendingPathComponent("posts").appendingPathComponent("\(id)")
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name:"_fields", value:"id,date,status,title,content,categories,featured_media")]
        var req = URLRequest(url: c.url!); req.setValue(authHeader, forHTTPHeaderField: "Authorization")
        req.setValue("RocketPoster/2.9 (macOS)", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req); try WordPressClient.throwIfBad(resp, data)
        return try JSONDecoder().decode(WPPost.self, from: data)
    }

    func uploadMedia(fileURL: URL, title: String?) async throws -> Media {
        let url = apiBase.appendingPathComponent("media")
        var req = URLRequest(url: url); req.httpMethod = "POST"
        req.setValue(authHeader, forHTTPHeaderField: "Authorization")
        let boundary = "Boundary-\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue("RocketPoster/2.9 (macOS)", forHTTPHeaderField: "User-Agent")

        var body = Data()
        if let t = title, !t.isEmpty {
            body.appendString("--\(boundary)\r\n")
            body.appendString("Content-Disposition: form-data; name=\"title\"\r\n\r\n")
            body.appendString(t + "\r\n")
        }
        let filename = fileURL.lastPathComponent
        let fileData = try Data(contentsOf: fileURL)
        let mime = MIMEType.forPath(filename)
        body.appendString("--\(boundary)\r\n")
        body.appendString("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n")
        body.appendString("Content-Type: \(mime)\r\n\r\n")
        body.append(fileData)
        body.appendString("\r\n")
        body.appendString("--\(boundary)--\r\n")

        req.httpBody = body
        let (data, resp) = try await URLSession.shared.data(for: req); try WordPressClient.throwIfBad(resp, data)
        let media = try JSONDecoder().decode(WPMediaResponse.self, from: data)
        return Media(id: media.id, sourceURL: media.source_url, title: media.title.rendered)
    }

    func createPost(title: String, contentHTML: String, categoryIDs: [Int], featuredMediaID: Int?, status: String) async throws -> Post {
        let url = apiBase.appendingPathComponent("posts")
        var req = URLRequest(url: url); req.httpMethod = "POST"
        req.setValue(authHeader, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("RocketPoster/2.9 (macOS)", forHTTPHeaderField: "User-Agent")
        struct Payload: Codable { let title: String; let content: String; let status: String; let categories: [Int]; let featured_media: Int? }
        let payload = Payload(title: title, content: contentHTML, status: status, categories: categoryIDs, featured_media: featuredMediaID)
        req.httpBody = try JSONEncoder().encode(payload)
        let (data, resp) = try await URLSession.shared.data(for: req); try WordPressClient.throwIfBad(resp, data)
        let post = try JSONDecoder().decode(WPPostResponse.self, from: data); return Post(id: post.id, link: post.link)
    }

    func updatePost(id: Int, title: String, contentHTML: String, categoryIDs: [Int], featuredMediaID: Int?, status: String) async throws -> Post {
        let url = apiBase.appendingPathComponent("posts").appendingPathComponent("\(id)")
        var req = URLRequest(url: url); req.httpMethod = "POST"
        req.setValue(authHeader, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("RocketPoster/2.9 (macOS)", forHTTPHeaderField: "User-Agent")
        struct Payload: Codable { let title: String; let content: String; let status: String; let categories: [Int]; let featured_media: Int? }
        let payload = Payload(title: title, content: contentHTML, status: status, categories: categoryIDs, featured_media: featuredMediaID)
        req.httpBody = try JSONEncoder().encode(payload)
        let (data, resp) = try await URLSession.shared.data(for: req); try WordPressClient.throwIfBad(resp, data)
        let post = try JSONDecoder().decode(WPPostResponse.self, from: data); return Post(id: post.id, link: post.link)
    }

    static func throwIfBad(_ response: URLResponse, _ data: Data) throws {
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String:Any],
               let code = obj["code"] as? String,
               let message = obj["message"] as? String {
                throw WPError.http("\(http.statusCode) \(code): \(message)")
            }
            let message = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw WPError.http(message)
        }
    }

    struct Media { let id: Int; let sourceURL: URL; let title: String? }
    struct Post { let id: Int; let link: URL }
}

// MARK: - Utils
private func markdownToHTML(_ text: String) -> String {
    // 1) Escaping minimieren (wir gehen von „sauberem“ Markdown aus)
    var s = text

    // 2) Links [Text](URL)
    s = s.replacingOccurrences(of: #"(?s)\[([^\]]+)\]\((https?:\/\/[^\s)]+)\)"#, with: "<a href=\"$2\" target=\"_blank\" rel=\"noopener\">$1</a>", options: .regularExpression)

    // 3) Fett **Text**
    s = s.replacingOccurrences(of: #"\*\*([^*]+)\*\*"#, with: "<strong>$1</strong>", options: .regularExpression)

    // 4) Überschriften #, ## (einfach)
    s = s.replacingOccurrences(of: #"(?m)^\#\#\s+(.+)$"#, with: "<h2>$1</h2>", options: .regularExpression)
    s = s.replacingOccurrences(of: #"(?m)^\#\s+(.+)$"#, with: "<h1>$1</h1>", options: .regularExpression)

    // 5) Absätze: Doppelte Zeilen → <p>, einfache → <br>
    let parts = s.components(separatedBy: "\n\n").map { part in
        part.replacingOccurrences(of: "\n", with: "<br>")
    }
    return parts.map { "<p>\($0)</p>" }.joined(separator: "\n")
}


enum WPError: LocalizedError {
    case http(String), misconfigured
    var errorDescription: String? {
        switch self {
        case .http(let msg): return msg
        case .misconfigured: return "Einstellungen unvollständig (URL, Benutzer, Passwort)."
        }
    }
}

enum MIMEType {
    static func forPath(_ filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "jpg","jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "heic": return "image/heic"
        case "webp": return "image/webp"
        default: return "application/octet-stream"
        }
    }
}

extension Data { mutating func appendString(_ s: String) { if let d = s.data(using: .utf8) { append(d) } } }

enum Keychain {
    static let service = "com.motionet.RocketPoster"
    static func save(service: String, account: String, value: String) {
        let data = Data(value.utf8)
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary); var v = q; v[kSecValueData as String] = data; SecItemAdd(v as CFDictionary, nil)
    }
    static func read(service: String, account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?; let status = SecItemCopyMatching(q as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

enum LaunchAgent {
    static let identifier = "com.motionet.RocketPoster"
    static var plistPath: String { (NSHomeDirectory() as NSString).appendingPathComponent("Library/LaunchAgents/\(identifier).plist") }
    static func toggle(enabled: Bool) { if enabled { install() } else { uninstall() } }
    static func install() {
        do {
            let fm = FileManager.default; let dir = (plistPath as NSString).deletingLastPathComponent
            if !fm.fileExists(atPath: dir) { try fm.createDirectory(atPath: dir, withIntermediateDirectories: true) }
            guard let execPath = Bundle.main.executableURL?.path else { return }
            let plist: [String: Any] = ["Label": identifier, "Program": execPath, "RunAtLoad": true]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: URL(fileURLWithPath: plistPath))
            _ = try? shell(["launchctl","unload",plistPath]); _ = try? shell(["launchctl","load",plistPath])
        } catch { print("LaunchAgent install error: \(error)") }
    }
    static func uninstall() { _ = try? shell(["launchctl","unload",plistPath]); try? FileManager.default.removeItem(atPath: plistPath) }
    @discardableResult static func shell(_ args: [String]) throws -> String {
        let t = Process(); t.launchPath = "/bin/bash"; t.arguments = ["-lc", args.map { "\"\($0)\"" }.joined(separator: " ")]; let p = Pipe(); t.standardOutput = p; t.standardError = p; try t.run(); t.waitUntilExit(); let d = p.fileHandleForReading.readDataToEndOfFile(); return String(data: d, encoding: .utf8) ?? ""
    }
}

