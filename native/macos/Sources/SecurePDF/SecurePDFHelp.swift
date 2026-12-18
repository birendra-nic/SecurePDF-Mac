import SwiftUI

private final class HelpNativeWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "f": HelpWindowController.shared.find(); return true
            case "w": performClose(nil); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor final class HelpWindowController: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = HelpWindowController()
    static let findNotification = Notification.Name("SecurePDF.Help.Find")
    @Published private(set) var isKey = false
    private var controller: NSWindowController?

    func show() {
        if controller == nil {
            let host = NSHostingController(rootView: SecurePDFHelp())
            let window = HelpNativeWindow(contentViewController: host)
            window.title = "SecurePDF Help"
            window.identifier = NSUserInterfaceItemIdentifier("SecurePDF.Help")
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.isReleasedWhenClosed = false
            window.tabbingMode = .disallowed
            window.delegate = self
            let available = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1100, height: 800)
            window.setContentSize(CGSize(width: min(1000, available.width - 40),
                                         height: min(720, available.height - 60)))
            window.contentMinSize = CGSize(width: 800, height: 560)
            window.center()
            controller = NSWindowController(window: window)
        }
        controller?.showWindow(nil)
        controller?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    func close() { controller?.window?.performClose(nil) }
    func find() { NotificationCenter.default.post(name: Self.findNotification, object: nil) }
    func windowDidBecomeKey(_ notification: Notification) { isKey = true }
    func windowDidResignKey(_ notification: Notification) { isKey = false }
    func windowWillClose(_ notification: Notification) { isKey = false }
}

struct SecurePDFHelp: View {
    @AppStorage("SecurePDF.HelpLanguage") private var languageCode = "hi"
    @State private var query = ""
    @State private var category = "All"
    @State private var selectedID: String? = "start"
    @FocusState private var searchFocused: Bool
    private var language: HelpLanguage { HelpLanguage(rawValue: languageCode) ?? .hindi }
    private var results: [HelpArticle] {
        HelpCatalog.articles.filter { (category == "All" || $0.category == category) && $0.matches(query) }
            .sorted { $0.searchPriority(query) < $1.searchPriority(query) }
    }
    private var article: HelpArticle? {
        results.first { $0.id == selectedID } ?? results.first
    }

    var body: some View {
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 10) {
                Picker("Help language / सहायता भाषा", selection: $languageCode) {
                    ForEach(HelpLanguage.allCases) { Text($0.title).tag($0.rawValue) }
                }.pickerStyle(.segmented).labelsHidden()
                    .help("Read Help in Hindi or English")
                    .padding(.horizontal, 12).padding(.top, 12)
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(language.text("Search Help", "Help में खोजें"), text: $query)
                        .textFieldStyle(.plain).focused($searchFocused)
                        .accessibilityLabel(language.text("Search Help", "Help में खोजें"))
                        .onExitCommand { query = "" }
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .help(language.text("Clear search", "खोज हटाएँ"))
                            .accessibilityLabel(language.text("Clear search", "खोज हटाएँ"))
                    }
                }.padding(8).background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                    .padding(.horizontal, 12).padding(.top, 12)
                Picker(language.text("Browse", "विषय चुनें"), selection: $category) {
                    Text(language.text("All tools", "सभी tools")).tag("All")
                    ForEach(HelpCatalog.categories, id: \.self) {
                        Text(HelpCatalog.category($0, language: language)).tag($0)
                    }
                }.padding(.horizontal, 12).padding(.top, 12)
                    .help(language.text("Filter help by task", "काम के अनुसार Help चुनें"))
                Text(language.text("\(results.count) topics", "\(results.count) विषय"))
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 14)
                List(selection: $selectedID) {
                    ForEach(results) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(language.text(item.title, item.hindiTitle))
                            Text(HelpCatalog.category(item.category, language: language))
                                .font(.caption).foregroundStyle(.secondary)
                        }.padding(.vertical, 4).tag(item.id)
                    }
                }.listStyle(.sidebar)
                    .accessibilityLabel(language.text("Help topics", "सहायता विषय"))
            }.navigationSplitViewColumnWidth(min: 230, ideal: 265, max: 340)
        } detail: {
            if let article {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(HelpCatalog.category(article.category, language: language))
                                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Text(language.text(article.title, article.hindiTitle))
                                .font(.largeTitle.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                            Label(language.text("Available offline", "ऑफ़लाइन उपलब्ध"), systemImage: "book.closed")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        section(language.text("Purpose", "उपयोग"),
                                text: language.text(article.summary, article.hindiSummary))
                        VStack(alignment: .leading, spacing: 8) {
                            Text(language.text("Where to find it", "कहाँ मिलेगा")).font(.headline)
                            Text(article.route).font(.callout.monospaced()).textSelection(.enabled)
                                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                        }
                        VStack(alignment: .leading, spacing: 14) {
                            Text(language.text("How to use", "कैसे इस्तेमाल करें")).font(.headline)
                            let steps = language == .hindi ? article.hindiSteps : article.steps
                            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                                HStack(alignment: .top, spacing: 12) {
                                    Text("\(index + 1)").font(.callout.weight(.semibold)).monospacedDigit()
                                        .foregroundStyle(.secondary).frame(width: 22, alignment: .trailing)
                                    Text(step).frame(maxWidth: .infinity, alignment: .leading)
                                }.accessibilityElement(children: .combine)
                            }
                        }
                        if !article.shortcut.isEmpty {
                            section(language.text("Keyboard shortcut", "कीबोर्ड शॉर्टकट"), text: article.shortcut)
                        }
                        if !article.note.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Label(language.text("Keep in mind", "ध्यान दें"), systemImage: "info.circle")
                                    .font(.headline)
                                Text(language.text(article.note, article.hindiNote))
                            }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                        }
                        Divider()
                        Text(language.text("For an unavailable command, see “Why is a tool unavailable?” in Troubleshooting.",
                                           "कोई command disabled हो तो समस्या का समाधान में “Tool disabled क्यों है?” देखें।"))
                            .font(.caption).foregroundStyle(.secondary)
                    }.textSelection(.enabled).padding(28).frame(maxWidth: 760, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.id(article.id)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "magnifyingglass").font(.largeTitle).foregroundStyle(.secondary)
                    Text(language.text("No matching help", "मिलता-जुलता विषय नहीं मिला")).font(.title2)
                    Text(language.text("Try a tool name in Hindi or English, or choose All tools.",
                                       "हिन्दी या English में tool का नाम खोजें या सभी tools चुनें।"))
                        .foregroundStyle(.secondary)
                    Button(language.text("Clear search and filters", "खोज और filter हटाएँ")) {
                        query = ""; category = "All"
                    }
                }.padding(24)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: HelpWindowController.findNotification)) { _ in
            searchFocused = true
        }
        .onChange(of: query) { _ in selectedID = results.first?.id }
        .onChange(of: category) { _ in selectedID = results.first?.id }
        .frame(minWidth: 800, minHeight: 560)
    }

    private func section(_ title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Text(text).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
