import AppKit
import Combine
import SwiftUI

struct FileEntry: Identifiable, Sendable {
    let url: URL
    let name: String
    let searchName: String
    let folder: String
    let modifiedAt: Date?

    var id: URL { url }

    init(url: URL, modifiedAt: Date?) {
        self.url = url
        self.modifiedAt = modifiedAt
        name = url.lastPathComponent
        searchName = Self.normalize(name)
        folder = url.deletingLastPathComponent().path
    }

    static func normalize(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .widthInsensitive], locale: .current)
    }
}

struct FileIndex: Sendable {
    var files: [FileEntry] = []
    var unreadable = 0

    static func scan(_ root: URL) -> Self {
        var index = Self()
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .contentModificationDateKey]
        guard let items = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in
                index.unreadable += 1
                return !Task.isCancelled
            }
        ) else {
            index.unreadable = 1
            return index
        }

        for case let url as URL in items {
            if Task.isCancelled { break }
            do {
                let values = try url.resourceValues(forKeys: Set(keys))
                if values.isDirectory == false || values.isPackage == true {
                    index.files.append(FileEntry(url: url, modifiedAt: values.contentModificationDate))
                }
            } catch {
                index.unreadable += 1
            }
        }
        return index
    }

    func search(_ query: String, newestFirst: Bool = true, limit: Int = 500) -> SearchResults {
        let terms = FileEntry.normalize(query).split(whereSeparator: \.isWhitespace)
        guard !terms.isEmpty else { return SearchResults() }
        var matches: [FileEntry] = []
        for file in files {
            if Task.isCancelled { return SearchResults() }
            if terms.allSatisfy({ file.searchName.contains($0) }) {
                matches.append(file)
            }
        }
        matches.sort { lhs, rhs in
            switch (lhs.modifiedAt, rhs.modifiedAt) {
            case let (left?, right?) where left != right:
                return newestFirst ? left > right : left < right
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                return lhs.url.path < rhs.url.path
            }
        }
        return SearchResults(files: Array(matches.prefix(limit)), total: matches.count)
    }
}

struct SearchResults: Sendable {
    var files: [FileEntry] = []
    var total = 0
}

@MainActor
final class SearchModel: ObservableObject {
    @Published var query = "" { didSet { search() } }
    @Published var selection: URL?
    @Published private(set) var newestFirst = true
    @Published private(set) var root = FileManager.default.homeDirectoryForCurrentUser
    @Published private(set) var scanning = false
    @Published private(set) var searching = false
    @Published private(set) var index = FileIndex()
    @Published private(set) var results = SearchResults()
    @Published var openError = false

    private var scanTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?

    func refresh() {
        scanTask?.cancel()
        searchTask?.cancel()
        scanning = true
        searching = false
        index = FileIndex()
        results = SearchResults()
        selection = nil
        let scope = root
        scanTask = Task { [weak self] in
            let worker = Task.detached(priority: .utility) { FileIndex.scan(scope) }
            let snapshot = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, let self else { return }
            index = snapshot
            scanning = false
            search()
        }
    }

    func reverseTimeOrder() {
        newestFirst.toggle()
        search(keeping: selection)
    }

    private func search(keeping previousSelection: URL? = nil) {
        searchTask?.cancel()
        results = SearchResults()
        selection = nil
        searching = false
        guard !scanning, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let snapshot = index
        let text = query
        let order = newestFirst
        searching = true
        searchTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            let worker = Task.detached(priority: .userInitiated) { snapshot.search(text, newestFirst: order) }
            let matches = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, let self else { return }
            results = matches
            selection = matches.files.first(where: { $0.id == previousSelection })?.id ?? matches.files.first?.id
            searching = false
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = root
        panel.prompt = "扫描此目录"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        root = folder
        refresh()
    }

    func open(_ url: URL) {
        openError = !NSWorkspace.shared.open(url)
    }

    func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

struct SearchView: View {
    @StateObject private var model = SearchModel()
    @FocusState private var searchFocused: Bool
    @State private var started = false
    @Environment(\.colorScheme) private var colorScheme
    private let accent = Color(red: 49 / 255, green: 95 / 255, blue: 197 / 255)

    private var surface: Color {
        colorScheme == .dark ? Color(nsColor: .windowBackgroundColor) : Color(white: 246 / 255)
    }

    private var border: Color {
        colorScheme == .dark ? Color(nsColor: .separatorColor) : Color(white: 222 / 255)
    }

    var body: some View {
        VStack(spacing: 0) {
            searchHeader.padding(.horizontal, 24)
            resultPanel.padding(.horizontal, 24)
            Rectangle().fill(border).frame(height: 1).padding(.top, 16)
            footer.padding(.horizontal, 24)
        }
        .frame(minWidth: 620, minHeight: 380)
        .background(surface)
        .tint(accent)
        .onAppear {
            searchFocused = true
            guard !started else { return }
            started = true
            model.refresh()
        }
        .alert("无法打开文件", isPresented: $model.openError) {
            Button("好", role: .cancel) {}
        } message: {
            Text("文件可能已移动、已删除，或没有可用的应用程序。")
        }
        .onReceive(NotificationCenter.default.publisher(for: .macSearchFocusRequest)) { _ in
            searchFocused = true
        }
        .background(WindowActionBridge())
    }

    private var searchHeader: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                DesignIcon("Search", size: 25)
                TextField("按文件名搜索", text: $model.query, prompt: Text(""))
                    .textFieldStyle(.plain)
                    .font(.system(size: 21, weight: .medium))
                    .focused($searchFocused)
                    .onSubmit { openSelection() }
                    .overlay(alignment: .leading) {
                        if model.query.isEmpty {
                            Text("按文件名搜索…")
                                .font(.system(size: 15))
                                .foregroundStyle(.secondary)
                                .padding(.leading, searchFocused ? 4 : 0)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                if !model.query.isEmpty {
                    Button {
                        model.query = ""
                        searchFocused = true
                    } label: {
                        DesignIcon("Clear", size: 18)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, 15)
            .frame(height: 59)
            .background(surface, in: RoundedRectangle(cornerRadius: 13))
            .overlay {
                RoundedRectangle(cornerRadius: 13)
                    .strokeBorder(accent.opacity(searchFocused ? 0.55 : 0.35), lineWidth: 1.25)
                    .allowsHitTesting(false)
            }

            HStack(spacing: 8) {
                DesignIcon("Folder", size: 20)
                Text(model.root == FileManager.default.homeDirectoryForCurrentUser
                     ? "用户目录" : (model.root.path as NSString).abbreviatingWithTildeInPath)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .help(model.root.path)
                Spacer()
                Button("选择目录", action: model.chooseFolder)
                    .buttonStyle(SearchButtonStyle(width: 86, border: border, accent: accent))
                Button(action: model.refresh) { DesignIcon("Refresh", size: 18) }
                    .buttonStyle(SearchButtonStyle(width: 34, border: border, accent: accent))
                    .keyboardShortcut("r")
                    .help("重新扫描目录")
                    .accessibilityLabel("重新扫描目录")
            }
            .frame(height: 34)
        }
        .padding(.top, 20)
        .padding(.bottom, 16)
    }

    private let timeColumnWidth: CGFloat = 145

    private var resultPanel: some View {
        VStack(spacing: 0) {
            if model.scanning {
                ProgressView("正在扫描目录…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.searching {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.results.files.isEmpty {
                let emptyQuery = model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                VStack(spacing: 8) {
                    DesignIcon("AppleSearch", size: 56)
                        .padding(.bottom, 8)
                    Text(emptyQuery ? "搜索本机文件" : "没有找到匹配文件")
                        .font(.system(size: 18, weight: .medium))
                    Text(emptyQuery ? "支持文件名、扩展名和多个关键词。" : "换个关键词，或选择其他目录。")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack {
                    Text("搜索结果 · \(model.results.total) 个匹配")
                    Spacer()
                    Button(action: model.reverseTimeOrder) {
                        Label("修改时间", systemImage: model.newestFirst ? "chevron.down" : "chevron.up")
                            .frame(width: timeColumnWidth, alignment: .trailing)
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(model.newestFirst ? "最新在前" : "最早在前")
                    .help(model.newestFirst ? "最新在前，点击切换为最早在前" : "最早在前，点击切换为最新在前")
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(minHeight: 32)
                .padding(.leading, 14)
                .padding(.trailing, 16)
                Divider()
                List(model.results.files, selection: $model.selection) { file in
                    HStack(spacing: 12) {
                        DesignIcon("File", size: 20)
                            .frame(width: 32, height: 32)
                            .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(file.name).font(.system(size: 14, weight: .medium)).lineLimit(1)
                            Text((file.folder as NSString).abbreviatingWithTildeInPath)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 0)
                        Group {
                            if let date = file.modifiedAt {
                                Text(date, format: .dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute())
                            } else {
                                Text("—")
                            }
                        }
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(width: timeColumnWidth, alignment: .trailing)
                        .padding(.trailing, 8)
                    }
                    .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                    .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
                    .contentShape(Rectangle())
                    .help(file.url.path)
                    .onTapGesture(count: 2) { model.open(file.url) }
                    .contextMenu {
                        Button("打开") { model.open(file.url) }
                        Button("在 Finder 中显示") { model.reveal(file.url) }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .background(surface, in: RoundedRectangle(cornerRadius: 13))
        .clipShape(RoundedRectangle(cornerRadius: 13))
        .overlay {
            RoundedRectangle(cornerRadius: 13)
                .strokeBorder(border)
                .allowsHitTesting(false)
        }
    }

    private var footer: some View {
        HStack(spacing: 9) {
            if !model.scanning {
                Text("已扫描 \(model.index.files.count) 个文件")
                if model.results.total > 500 { Text("显示前 500 个") }
                if model.index.unreadable > 0 { Text("无法读取 \(model.index.unreadable) 处") }
            }
            Spacer()
            Button("在 Finder 中显示") {
                if let url = model.selection { model.reveal(url) }
            }
            .buttonStyle(SearchButtonStyle(width: 140, border: border, accent: accent))
            .disabled(model.selection == nil)
            Button("打开", action: openSelection)
                .buttonStyle(SearchButtonStyle(width: 91, border: border, accent: accent, primary: true))
                .disabled(model.selection == nil)
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .padding(.top, 10)
        .padding(.bottom, 14)
    }

    private func openSelection() {
        if let url = model.selection { model.open(url) }
    }
}

private struct DesignIcon: View {
    let name: String
    let size: CGFloat

    private static let images = ["Search", "Clear", "Folder", "Refresh", "File", "AppleSearch"]
        .reduce(into: [String: NSImage]()) { images, name in
            guard let url = Bundle.main.url(forResource: name, withExtension: "svg") else { return }
            images[name] = NSImage(contentsOf: url)
        }

    init(_ name: String, size: CGFloat) {
        self.name = name
        self.size = size
    }

    var body: some View {
        Group {
            if let image = Self.images[name] {
                Image(nsImage: image).resizable().scaledToFit()
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct SearchButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    let width: CGFloat
    let border: Color
    let accent: Color
    var primary = false

    func makeBody(configuration: Configuration) -> some View {
        let emphasized = enabled && primary
        return configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(emphasized ? Color.white : enabled ? Color.primary : Color.secondary)
            .frame(width: width, height: 34)
            .background {
                RoundedRectangle(cornerRadius: 8)
                    .fill(emphasized ? accent : enabled ? Color.clear : Color.primary.opacity(0.03))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(emphasized ? Color.clear : border)
            }
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .opacity(configuration.isPressed ? 0.77 : 1)
    }
}

private struct SearchMenu: View {
    var body: some View {
        Button("打开 MacSearch") { SearchPresenter.shared.show() }
        Button("快捷键设置…") { ShortcutSettingsOpener.open() }
        Divider()
        Button("退出 MacSearch") { NSApplication.shared.terminate(nil) }
    }
}

private struct MenuBarLabel: View {
    @Environment(\.openWindow) private var openWindow

    private var icon: Image {
        guard let url = Bundle.main.url(forResource: "MacSearchMenu", withExtension: "svg"),
              let image = NSImage(contentsOf: url) else {
            return Image(systemName: "magnifyingglass")
        }
        image.isTemplate = true
        return Image(nsImage: image).renderingMode(.template)
    }

    var body: some View {
        icon
            .accessibilityLabel("MacSearch")
            .onAppear { SearchPresenter.shared.openWindowAction = openWindow }
    }
}

@main
struct FileSearchApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("MacSearch", id: "search") { SearchView() }
            .defaultSize(width: 736, height: 466)
            .commands { CommandGroup(replacing: .newItem) {} }
        Window("快捷键设置", id: "shortcut-settings") {
            ShortcutSettingsView(center: HotKeyCenter.shared)
        }
        .windowResizability(.contentSize)
        MenuBarExtra {
            SearchMenu()
        } label: {
            MenuBarLabel()
        }
    }
}
