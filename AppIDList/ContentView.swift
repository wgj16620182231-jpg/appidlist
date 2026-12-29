import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        TabView {
            AppListView()
                .tabItem { Label("应用", systemImage: "square.grid.2x2") }
            DiagnosticsView()
                .tabItem { Label("诊断", systemImage: "stethoscope") }
            AboutView()
                .tabItem { Label("关于", systemImage: "info.circle") }
        }
        .overlay(alignment: .bottom) {
            if let toast = store.toast {
                Text(toast)
                    .font(.subheadline)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .shadow(radius: 6)
                    .padding(.bottom, 64)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: store.toast)
        .task {
            if store.entries.isEmpty {
                await store.refresh()
            }
        }
    }
}

// MARK: - App list

struct AppListView: View {
    @EnvironmentObject var store: AppStore
    @State private var searchText = ""
    @State private var filter: AppFilter = .user
    @State private var selected: AppEntry?
    @State private var showingImporter = false
    @State private var exportURL: URL?
    @State private var showingConsent = false
    @State private var exporting = false
    @AppStorage("showSystemServices") private var showSystemServices = false

    private var filtered: [AppEntry] {
        store.entries.filter { entry in
            let matchesFilter: Bool
            switch filter {
            case .all: matchesFilter = true
            case .user: matchesFilter = entry.category == .user || entry.category == .unknown
                || entry.category == .manual
            case .system: matchesFilter = entry.category == .system
            case .manual: matchesFilter = entry.category == .manual
            }
            guard matchesFilter else { return false }
            // Hide system internal services (com.apple.* with no real name,
            // e.g. BrowserKitViewService) unless the user opts in. Data is
            // untouched: batch export still exports everything.
            if !showSystemServices, entry.bundleID.hasPrefix("com.apple."),
               AppStore.isPoorName(entry) {
                return false
            }
            guard !searchText.isEmpty else { return true }
            return entry.name.localizedCaseInsensitiveContains(searchText)
                || entry.bundleID.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("筛选", selection: $filter) {
                    ForEach(AppFilter.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)

                if !store.lookupConsent {
                    HStack(spacing: 8) {
                        Image(systemName: "photo.on.rectangle.angled")
                        Text("联网拉图标未开启，很多图标会是占位图")
                            .font(.footnote)
                        Spacer()
                        Button("开启") {
                            store.lookupConsent = true
                            store.lookupAsked = true
                            Task { await store.fetchMissingIcons() }
                        }
                        .font(.footnote.bold())
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.12))
                }

                if store.isFetchingIcons {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在补全名称和图标 \(store.lookupDone)/\(store.lookupTotal)，补好的会直接显示")
                                .font(.footnote)
                        }
                        if store.lookupTotal > 0 {
                            ProgressView(value: Double(store.lookupDone),
                                         total: Double(store.lookupTotal))
                        }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .background(Color.blue.opacity(0.10))
                }

                List(filtered) { entry in
                    AppRow(entry: entry)
                        .contentShape(Rectangle())
                        .onTapGesture { store.copyBundleID(entry) }
                        .swipeActions(edge: .trailing) {
                            Button {
                                selected = entry
                            } label: {
                                Label("详情", systemImage: "info.circle")
                            }
                            Button {
                                Task { await store.saveIconToPhotos(entry) }
                            } label: {
                                Label("存图标", systemImage: "square.and.arrow.down")
                            }
                            .tint(.green)
                        }
                        .contextMenu {
                            Button {
                                store.copyBundleID(entry)
                            } label: { Label("复制 Bundle ID", systemImage: "doc.on.doc") }
                            Button {
                                selected = entry
                            } label: { Label("查看详情", systemImage: "info.circle") }
                            Button {
                                Task { await store.saveIconToPhotos(entry) }
                            } label: { Label("保存图标到相册", systemImage: "photo") }
                        }
                }
                .listStyle(.plain)
                .overlay {
                    if store.isLoading && store.entries.isEmpty {
                        VStack(spacing: 12) {
                            ProgressView()
                            Text("正在识别已安装应用…")
                                .foregroundStyle(.secondary)
                        }
                    } else if filtered.isEmpty && !store.isLoading {
                        ContentUnavailableView(
                            "没有找到应用",
                            systemImage: "magnifyingglass",
                            description: Text(store.entries.count <= 1
                                ? "枚举没成功，请到「诊断」页看原因，或导入 IPA 手动添加"
                                : "换个关键词或筛选试试"))
                    }
                }
            }
            .navigationTitle("包名与图标")
            .searchable(text: $searchText, prompt: "搜索应用名称或 Bundle ID")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Text("共 \(filtered.count) 个")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showingImporter = true
                    } label: {
                        Image(systemName: "square.and.arrow.down.on.square")
                    }
                    .accessibilityLabel("导入 IPA")
                    Menu {
                        Button {
                            exporting = true
                            Task {
                                exportURL = await store.exportAllIcons()
                                exporting = false
                            }
                        } label: {
                            Label("导出全部图标 ZIP", systemImage: "archivebox")
                        }
                        Button {
                            Task { await store.fetchMissingIcons(manual: true) }
                        } label: {
                            Label("重新拉取名称和图标", systemImage: "photo.on.rectangle.angled")
                        }
                        Button {
                            Task { await store.refresh() }
                        } label: {
                            Label("重新识别", systemImage: "arrow.clockwise")
                        }
                    } label: {
                        if exporting {
                            ProgressView()
                        } else {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
            }
            .refreshable { await store.refresh() }
            .sheet(item: $selected) { entry in
                AppDetailView(entry: entry)
                    .environmentObject(store)
            }
            .sheet(item: $exportURL) { url in
                ShareSheet(items: [url])
            }
            .fileImporter(
                isPresented: $showingImporter,
                allowedContentTypes: Self.importTypes,
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first {
                        store.importIPA(at: url)
                    }
                case .failure(let error):
                    store.showToast("选择文件失败：\(error.localizedDescription)")
                }
            }
            .alert("联网拉取图标说明", isPresented: $showingConsent) {
                Button("允许联网拉图标") {
                    store.lookupConsent = true
                    store.lookupAsked = true
                    Task { await store.fetchMissingIcons() }
                }
                Button("先不联网", role: .cancel) {
                    store.lookupAsked = true
                }
            } message: {
                Text("为了显示高清图标，本应用会把已安装应用的 Bundle ID 发送给 Apple 的 App Store 查询接口（itunes.apple.com），只发送 Bundle ID 和商店地区，不发送其他数据。签名安装或已下架的应用查不到商店图标。你可以随时在「关于」页关闭。")
            }
            .onAppear {
                if !store.lookupAsked {
                    showingConsent = true
                }
            }
        }
    }

    private static var importTypes: [UTType] {
        var types: [UTType] = [.zip, .data]
        if let ipa = UTType(filenameExtension: "ipa") {
            types.insert(ipa, at: 0)
        }
        return types
    }
}

struct AppRow: View {
    @EnvironmentObject var store: AppStore
    let entry: AppEntry

    var body: some View {
        HStack(spacing: 12) {
            let icon = IconService.shared.icon(for: entry)
            Image(uiImage: icon.image)
                .resizable()
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 11))
                .overlay(
                    RoundedRectangle(cornerRadius: 11)
                        .stroke(Color.primary.opacity(0.08))
                )
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name)
                    .font(.body)
                    .lineLimit(1)
                Text(entry.bundleID)
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Image(systemName: "doc.on.doc")
                .foregroundStyle(.tertiary)
                .font(.footnote)
        }
        .padding(.vertical, 4)
        .id("\(entry.bundleID)-\(store.iconVersion)")
    }
}

// MARK: - Detail

struct AppDetailView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) var dismiss
    let entry: AppEntry
    @State private var shareURL: URL?

    /// Always show the store's current copy so a name/icon filled in while
    /// the sheet is open (or after 重新拉取) updates in place.
    private var liveEntry: AppEntry {
        store.entries.first(where: { $0.bundleID == entry.bundleID }) ?? entry
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    let icon = IconService.shared.icon(for: liveEntry)
                    Image(uiImage: icon.image)
                        .resizable()
                        .frame(width: 160, height: 160)
                        .clipShape(RoundedRectangle(cornerRadius: 36))
                        .shadow(radius: 8)
                        .id("\(liveEntry.bundleID)-\(store.iconVersion)")

                    VStack(spacing: 6) {
                        Text(liveEntry.name)
                            .font(.title2.bold())
                            .multilineTextAlignment(.center)
                        Text(liveEntry.bundleID)
                            .font(.body.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .multilineTextAlignment(.center)
                    }

                    VStack(spacing: 12) {
                        Button {
                            store.copyBundleID(liveEntry)
                        } label: {
                            Label("复制 Bundle ID", systemImage: "doc.on.doc")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)

                        HStack(spacing: 12) {
                            Button {
                                Task { await store.saveIconToPhotos(liveEntry) }
                            } label: {
                                Label("保存到相册", systemImage: "photo")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)

                            Button {
                                if let url = store.shareableIconFile(for: liveEntry) {
                                    shareURL = url
                                } else {
                                    store.showToast("还没有取到真实图标，先联网拉取或导入它的 IPA")
                                }
                            } label: {
                                Label("分享图标", systemImage: "square.and.arrow.up")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        }

                        Button {
                            Task { await store.refetchIcon(for: liveEntry) }
                        } label: {
                            Label(store.isFetchingIcons ? "正在补全…" : "重新拉取名称和图标",
                                  systemImage: "arrow.clockwise")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(store.isFetchingIcons)
                    }

                    GroupBox("信息") {
                        VStack(alignment: .leading, spacing: 10) {
                            infoRow("类别", liveEntry.category.rawValue)
                            if let version = liveEntry.version {
                                infoRow("版本", version)
                            }
                            infoRow("识别来源", liveEntry.enumSource)
                            infoRow("图标来源", icon.source.rawValue)
                            if icon.source == .placeholder {
                                Text("没取到真实图标：开启联网拉图标可从 App Store 补全；签名安装/下架应用请在列表页导入它的 IPA 提取图标。")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding()
            }
            .navigationTitle("应用详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(item: $shareURL) { url in
                ShareSheet(items: [url])
            }
        }
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }
}

// MARK: - Diagnostics

struct DiagnosticsView: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        NavigationStack {
            List {
                Section("识别结果") {
                    LabeledContent("应用总数", value: "\(store.entries.count)")
                    let stats = store.iconStats()
                    LabeledContent("真实图标", value: "\(stats.real) 个")
                    LabeledContent("占位图标", value: "\(stats.placeholder) 个")
                    LabeledContent("系统", value: "iOS \(UIDevice.current.systemVersion)")
                }

                Section("枚举路线") {
                    if store.routeResults.isEmpty {
                        Text("还没运行枚举，下拉列表页刷新或点下面按钮")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(store.routeResults) { result in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Image(systemName: result.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .foregroundStyle(result.success ? .green : .red)
                                Text(result.route)
                                Spacer()
                                Text("\(result.count) 个")
                                    .foregroundStyle(.secondary)
                            }
                            Text(result.detail)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if store.entries.count <= 1 {
                    Section("没识别到怎么办") {
                        Text("1. 签名安装时不要改 Bundle ID 本身（保持 com.wgj.appidlist）。签名工具生成的随机标识通常仍可枚举；枚举失败时再尝试开启「匹配描述文件标识」重新签名。")
                        Text("2. 重启手机后再打开本应用试一次。")
                        Text("3. 仍不行的话，把下面诊断文本复制发给开发者，并注明你的 iOS 具体版本和签名工具。")
                        Text("4. 临时办法：在「应用」页导入 IPA，可手动添加应用并提取图标。")
                    }
                    .font(.subheadline)
                }

                Section("联网补全名称/图标") {
                    LabeledContent("联网拉图标", value: store.lookupConsent ? "已允许" : "未允许")
                    if store.isFetchingIcons {
                        LabeledContent("正在补全", value: "\(store.lookupDone)/\(store.lookupTotal)")
                    }
                    let diag = store.lookupDiagnostics
                    if let date = diag.lastDate {
                        LabeledContent("最近一次拉取",
                                       value: date.formatted(date: .numeric, time: .standard))
                        LabeledContent("商店地区", value: diag.regions.joined(separator: " / "))
                        LabeledContent("请求批数", value: "\(diag.batches) 批")
                        LabeledContent("补到名称", value: "\(diag.nameSuccess) 个")
                        LabeledContent("补到图标", value: "\(diag.iconSuccess) 个")
                        LabeledContent("没查到", value: "\(diag.notFound) 个")
                        LabeledContent("跳过系统应用", value: "\(diag.skippedSystem) 个")
                        if let status = diag.lastHTTPStatus {
                            LabeledContent("lookup HTTP 状态", value: "\(status)")
                        }
                        if let error = diag.lastError {
                            Text(error).font(.footnote).foregroundStyle(.red)
                        }
                    } else {
                        Text("还没运行过联网补全").foregroundStyle(.secondary)
                    }
                    LabeledContent("缓存的名称", value: "\(IconService.shared.lookupNames.count) 个")
                    Button {
                        Task { await store.fetchMissingIcons(manual: true) }
                    } label: {
                        Label("重新拉取名称和图标", systemImage: "photo.on.rectangle.angled")
                    }
                    .disabled(store.isFetchingIcons)
                }

                Section("日志") {
                    Text(store.diagnosticLog.joined(separator: "\n"))
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                }

                Section {
                    Button {
                        UIPasteboard.general.string = store.diagnosticText()
                        store.showToast("诊断文本已复制")
                    } label: {
                        Label("复制诊断文本", systemImage: "doc.on.doc")
                    }
                    Button {
                        Task { await store.refresh() }
                    } label: {
                        Label("重新识别", systemImage: "arrow.clockwise")
                    }
                }
            }
            .navigationTitle("诊断")
        }
    }
}

// MARK: - About

struct AboutView: View {
    @EnvironmentObject var store: AppStore
    @AppStorage("showSystemServices") private var showSystemServicesAbout = false

    var body: some View {
        NavigationStack {
            List {
                Section("包名与图标") {
                    Text("列出手机里已安装应用的名称、Bundle ID 和图标，点一行复制 Bundle ID，可保存单个图标或批量导出全部图标。")
                    LabeledContent("版本", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-")
                    LabeledContent("Bundle ID", value: "com.wgj.appidlist")
                }
                Section("安装方式") {
                    Text("这是普通签名版应用，不是越狱插件：用你自己的证书签名未签名 IPA 后，在非越狱 iOS 27 设备上安装使用，不需要 TrollStore、不用 root 权限。")
                    Text("签名时请不要修改 Bundle ID 本身（保持 com.wgj.appidlist）。签名工具生成的随机标识实测通常仍可枚举；只有枚举失败时再尝试开启「匹配描述文件标识」重新签名。")
                        .foregroundStyle(.secondary)
                }
                Section("联网图标") {
                    Toggle("允许联网拉取 App Store 图标", isOn: $store.lookupConsent)
                        .onChange(of: store.lookupConsent) { _, enabled in
                            store.lookupAsked = true
                            if enabled {
                                Task { await store.fetchMissingIcons() }
                            }
                        }
                    Text("开启后会把 Bundle ID 发送给 Apple 的 App Store 查询接口拉取高清图标，只发送 Bundle ID 和商店地区。关闭后只用本机图标和导入的图标。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("列表显示") {
                    Toggle("显示系统内部服务", isOn: $showSystemServicesAbout)
                    Text("默认隐藏没有真实名称的系统内部服务（如 BrowserKitViewService），只影响列表显示，批量导出仍包含全部应用。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("隐私") {
                    Text("本应用只读取应用清单元数据（名称、Bundle ID、类别），不读取其他应用的数据内容。导出的图标和清单只经你操作的分享面板离开手机。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("开源致谢") {
                    Text("应用枚举技术参考开源项目 hotd0g（lostfnm）与 WQ Files（kolbicz），遵循 GPL-3.0 许可证，源码仓库内附 LICENSE 与署名。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("关于")
        }
    }
}

// MARK: - Share sheet

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

extension URL: @retroactive Identifiable {
    public var id: String { absoluteString }
}
