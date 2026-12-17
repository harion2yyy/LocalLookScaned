import SwiftUI
import PDFKit
import UniformTypeIdentifiers

@main
struct LocalLookScanedApp: App {
    var body: some Scene {
        WindowGroup("LocalLookScaned") {
            ContentView()
                .frame(minWidth: 960, minHeight: 640)
        }
        .windowToolbarStyle(.unified(showsTitle: true))
    }
}

// MARK: - 预览对比模式
enum PreviewCompareMode: String, CaseIterable, Identifiable {
    case split = "滑动对比"
    case scannedOnly = "扫描效果"
    case originalOnly = "原始文档"
    
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .split: return "slider.horizontal.below.square.and.square.filled"
        case .scannedOnly: return "doc.viewfinder"
        case .originalOnly: return "doc.richtext"
        }
    }
}

// MARK: - 同名文件覆盖决策
enum OverwriteDecision {
    case overwriteOnce
    case skipOnce
    case overwriteAll
    case skipAll
}

struct ContentView: View {
    @State private var files: [FileItem] = []
    @State private var selectedFileID: UUID?
    // 启动时自动加载上次保存的设定；首次运行默认为「高清彩扫」
    @State private var settings: ScanSettings = ScanSettings.loadSaved()
    
    // UI 布局与对比状态
    @State private var showInspector: Bool = true
    @State private var compareMode: PreviewCompareMode = .split
    @State private var splitRatio: CGFloat = 0.5
    @State private var zoomScale: CGFloat = 1.0
    
    // 预览图像数据
    @State private var previewPDF: PDFDocument?
    @State private var currentPageIndex: Int = 0
    @State private var originalImage: NSImage?
    @State private var scannedImage: NSImage?
    @State private var isLoadingDocument = false
    @State private var previewErrorMessage: String? = nil
    
    // 批量任务状态
    @State private var isBatchRunning = false
    @State private var isDropTargeted = false
    
    private let engine = ScannerEngine()
    
    var body: some View {
        NavigationSplitView {
            sidebarView
                .navigationSplitViewColumnWidth(min: 230, ideal: 260, max: 340)
        } detail: {
            canvasDetailView
                .inspector(isPresented: $showInspector) {
                    inspectorPanel
                        .inspectorColumnWidth(min: 280, ideal: 305, max: 360)
                }
        }
        .toolbar {
            mainToolbarContent
        }
        .onChange(of: selectedFileID) { _, _ in
            loadSelectedDocument()
        }
        .onChange(of: settings) { _, newValue in
            // 每次改动参数自动持久化记忆，下次打开软件直接恢复
            newValue.save()
            refreshScannedPreviewOnly()
        }
        .onChange(of: currentPageIndex) { _, _ in
            refreshBothPreviews()
        }
    }
    
    // MARK: - 1. 顶部一体化窗口工具栏 (Unified Toolbar)
    @ToolbarContentBuilder
    private var mainToolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button(action: selectFilesViaPanel) {
                Label("添加文件", systemImage: "plus")
            }
            .help("导入 PDF、Word 或图片")
            
            if !files.isEmpty {
                Button(action: clearAllFiles) {
                    Label("清空列表", systemImage: "trash")
                }
                .help("清空全部待处理文件")
            }
        }
        
        ToolbarItem(placement: .principal) {
            Picker("预览模式", selection: $compareMode.animation(.snappy(duration: 0.25))) {
                ForEach(PreviewCompareMode.allCases) { mode in
                    Label(mode.rawValue, systemImage: mode.icon)
                        .tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 270)
        }
        
        ToolbarItemGroup(placement: .primaryAction) {
            if let doc = previewPDF, doc.pageCount > 1 {
                HStack(spacing: 4) {
                    Button(action: { withAnimation(.snappy) { currentPageIndex = max(0, currentPageIndex - 1) } }) {
                        Image(systemName: "chevron.left")
                    }
                    .disabled(currentPageIndex == 0)
                    .keyboardShortcut(.leftArrow, modifiers: []) // <--- 新增：单按左方向键 ← 上一页
                    .help("上一页 (←)")
                    
                    Text("\(currentPageIndex + 1) / \(doc.pageCount)")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 46)
                    
                    Button(action: { withAnimation(.snappy) { currentPageIndex = min(doc.pageCount - 1, currentPageIndex + 1) } }) {
                        Image(systemName: "chevron.right")
                    }
                    .disabled(currentPageIndex >= doc.pageCount - 1)
                    .keyboardShortcut(.rightArrow, modifiers: []) // <--- 新增：单按右方向键 → 下一页
                    .help("下一页 (→)")
                }
                .padding(.trailing, 6)
            }
            
            Button(action: startBatchExport) {
                HStack(spacing: 6) {
                    if isBatchRunning {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "scanner.fill")
                    }
                    Text(isBatchRunning ? "处理中..." : "批量导出 (\(files.count))")
                        .fontWeight(.medium)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.accentColor)
            .disabled(files.isEmpty || isBatchRunning)
            
            Button(action: { withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) { showInspector.toggle() } }) {
                Label("参数面板", systemImage: "sidebar.right")
            }
            .help("显示或隐藏右侧扫描参数面板")
        }
    }
    
    // MARK: - 2. 左侧毛玻璃文件队列侧边栏
    private var sidebarView: some View {
        VStack(spacing: 0) {
            if files.isEmpty {
                emptyDropZone
            } else {
                List(selection: $selectedFileID) {
                    Section {
                        ForEach(files) { item in
                            FileQueueRow(item: item) {
                                removeFile(item.id)
                            }
                            .tag(item.id)
                        }
                    } header: {
                        HStack {
                            Text("文件队列")
                            Spacer()
                            Text("\(completedCount)/\(files.count) 完成")
                                .font(.caption2.monospacedDigit())
                        }
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
            }
            
            if !files.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "tray.and.arrow.down")
                        .font(.caption)
                    Text("继续拖入文件或文件夹可追加")
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial)
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [6, 4]))
                    .background(Color.accentColor.opacity(0.08).clipShape(RoundedRectangle(cornerRadius: 12)))
                    .padding(8)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: isDropTargeted)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform: handleDrop)
    }
    
    private var emptyDropZone: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.12))
                    .frame(width: 72, height: 72)
                Image(systemName: "doc.viewfinder.fill")
                    .font(.system(size: 32, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }
            
            Text("拖入文档开始扫描转换")
                .font(.headline)
            
            Text("支持批量导入 PDF、Word (.docx)\nRTF、TXT 及常见图片格式")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
            
            Button("选择本地文件...") {
                selectFilesViaPanel()
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .padding(.top, 4)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    
    // MARK: - 3. 中央高清画布（随窗口拉伸实时自适应缩放）
    private var canvasDetailView: some View {
        GeometryReader { viewportGeo in
            ZStack {
                CanvasBackgroundView()
                
                if isLoadingDocument {
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.large)
                        Text("正在离线渲染文档排版...")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(28)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .transition(.scale(scale: 0.95).combined(with: .opacity))
                } else if let scanned = scannedImage, let original = originalImage {
                    let horizontalPadding: CGFloat = 56
                    let verticalPadding: CGFloat = 84
                    let baseAvailW = max(viewportGeo.size.width - horizontalPadding, 200)
                    let baseAvailH = max(viewportGeo.size.height - verticalPadding, 200)
                    
                    if zoomScale <= 1.01 {
                        BeforeAfterCanvas(
                            originalImage: original,
                            scannedImage: scanned,
                            mode: compareMode,
                            splitRatio: $splitRatio
                        )
                        .frame(
                            width: baseAvailW * zoomScale,
                            height: baseAvailH * zoomScale
                        )
                        .padding(.bottom, 22)
                    } else {
                        ScrollView([.horizontal, .vertical], showsIndicators: true) {
                            BeforeAfterCanvas(
                                originalImage: original,
                                scannedImage: scanned,
                                mode: compareMode,
                                splitRatio: $splitRatio
                            )
                            .frame(
                                width: baseAvailW * zoomScale,
                                height: baseAvailH * zoomScale
                            )
                            .padding(28)
                        }
                    }
                } else if let errMsg = previewErrorMessage {
                    ContentUnavailableView {
                        Label("文档加载失败", systemImage: "exclamationmark.triangle.fill")
                    } description: {
                        Text(errMsg)
                    }
                } else {
                    ContentUnavailableView {
                        Label("暂无文档预览", systemImage: "scanner")
                    } description: {
                        Text("从左侧列表选择一份文档，即可在此实时滑动对比原稿与扫描效果")
                    }
                }
                
                if scannedImage != nil && !isLoadingDocument {
                    VStack {
                        Spacer()
                        floatingCanvasHUD
                            .padding(.bottom, 16)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .frame(width: viewportGeo.size.width, height: viewportGeo.size.height)
        }
        .animation(.snappy(duration: 0.25), value: isLoadingDocument)
    }
    
    private var floatingCanvasHUD: some View {
        HStack(spacing: 14) {
            if compareMode == .split {
                Button("左: 原稿") {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { splitRatio = 0.85 }
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                
                Button("居中 50%") {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { splitRatio = 0.5 }
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.semibold))
                
                Button("右: 扫描件") {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { splitRatio = 0.15 }
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                
                Divider().frame(height: 14)
            }
            
            HStack(spacing: 8) {
                Button(action: { withAnimation(.snappy) { zoomScale = max(0.6, zoomScale - 0.15) } }) {
                    Image(systemName: "minus.magnifyingglass")
                }
                .buttonStyle(.plain)
                
                Text(abs(zoomScale - 1.0) < 0.02 ? "自适应" : "\(Int(zoomScale * 100))%")
                    .font(.caption.monospacedDigit())
                    .frame(width: 44)
                    .onTapGesture {
                        withAnimation(.snappy) { zoomScale = 1.0 }
                    }
                    .help("点击恢复随窗口自适应大小")
                
                Button(action: { withAnimation(.snappy) { zoomScale = min(2.5, zoomScale + 0.15) } }) {
                    Image(systemName: "plus.magnifyingglass")
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
    }
    
    // MARK: - 4. 右侧现代圆角卡片式参数检视器 (Inspector)
    private var inspectorPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Label("快速风格预设", systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    
                    HStack(spacing: 8) {
                        presetButton("高清彩扫", icon: "camera.aperture") {
                            settings = ScanSettings() // 默认即高清彩扫
                        }
                        presetButton("黑白复印", icon: "doc.fill") {
                            var s = ScanSettings()
                            s.isGrayscale = true
                            s.yellowishPaper = false
                            s.contrast = 1.32
                            s.blurRadius = 0.40
                            s.noiseLevel = 0.0018
                            s.dpi = 200
                            s.jpegQuality = 0.78
                            settings = s
                        }
                        presetButton("泛黄档案", icon: "clock.fill") {
                            var s = ScanSettings()
                            s.isGrayscale = false
                            s.yellowishPaper = true
                            s.contrast = 1.18
                            s.blurRadius = 0.50
                            s.noiseLevel = 0.0025
                            s.dpi = 200
                            s.jpegQuality = 0.78
                            settings = s
                        }
                    }
                }
                
                InspectorCard(title: "色彩与纸张纹理", icon: "paintpalette.fill") {
                    Toggle("黑白 / 灰度激光扫描", isOn: $settings.isGrayscale)
                    Toggle("陈旧泛黄纸张色调", isOn: $settings.yellowishPaper)
                    Toggle("保留扫描仪边缘暗框", isOn: $settings.showBorder)
                    
                    Divider().padding(.vertical, 4)
                    
                    ModernSliderRow(title: "曝光亮度", value: $settings.brightness, range: -0.25...0.25, format: "%+.2f")
                    ModernSliderRow(title: "碳粉对比度", value: $settings.contrast, range: 0.8...2.5, format: "%.2fx")
                }
                
                InspectorCard(title: "进纸器物理歪斜", icon: "rotate.right.fill") {
                    ModernSliderRow(
                        title: "基础倾斜角",
                        value: $settings.baseRotateAngle,
                        range: -0.40...0.40,
                        step: 0.01,
                        format: "%+.2f°"
                    )
                    ModernSliderRow(
                        title: "每页随机浮动",
                        value: $settings.rotateVariance,
                        range: 0.00...0.50,
                        step: 0.05,
                        format: "±%.2f°"
                    )
                }
                
                InspectorCard(title: "光学镜头与压缩特征", icon: "sensor.fill") {
                    ModernSliderRow(title: "镜头微失焦", value: $settings.blurRadius, range: 0.0...1.8, format: "%.2f")
                    // CMOS 颗粒噪点：底层 0.0000 ~ 0.0050，配合新引擎收敛算法，右上角直观显示 0% ~ 100%
                    ModernSliderRow(
                        title: "CMOS 颗粒噪点",
                        value: $settings.noiseLevel,
                        range: 0.0...0.005,
                        step: 0.0001,
                        format: "%.0f%%",
                        multiplier: 20000
                    )
                    ModernSliderRow(title: "输出分辨率", value: $settings.dpi, range: 100...300, step: 25, format: "%.0f DPI")
                    ModernSliderRow(title: "JPG 压缩痕迹", value: $settings.jpegQuality, range: 0.4...0.95, format: "%.0f%%", multiplier: 100)
                }
                
                Button(action: {
                    withAnimation(.snappy) {
                        settings = ScanSettings() // 恢复为默认高清彩扫并自动存盘
                    }
                }) {
                    Label("恢复默认（高清彩扫）", systemImage: "arrow.counterclockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
            }
            .padding(16)
        }
    }
    
    private func presetButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.snappy) { action() }
        } label: {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                Text(title)
                    .font(.caption2.weight(.medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }
    
    // MARK: - 数据与业务方法
    private var completedCount: Int {
        files.filter {
            if case .completed = $0.status { return true }
            return false
        }.count
    }
    
    private func clearAllFiles() {
        withAnimation(.snappy) {
            files.removeAll()
            selectedFileID = nil
            previewPDF = nil
            originalImage = nil
            scannedImage = nil
            previewErrorMessage = nil
        }
    }
    
    private func removeFile(_ id: UUID) {
        withAnimation(.snappy) {
            files.removeAll { $0.id == id }
            if selectedFileID == id {
                selectedFileID = files.first?.id
                if selectedFileID == nil {
                    previewPDF = nil
                    originalImage = nil
                    scannedImage = nil
                    previewErrorMessage = nil
                }
            }
        }
    }
    
    private func selectFilesViaPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        if panel.runModal() == .OK {
            appendURLs(panel.urls)
        }
    }
    
    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard let data = item as? Data,
                      let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                DispatchQueue.main.async {
                    appendURLs([url])
                }
            }
        }
        return true
    }
    
    private func appendURLs(_ urls: [URL]) {
        var collected: [URL] = []
        let fm = FileManager.default
        
        for url in urls {
            let hasScope = url.startAccessingSecurityScopedResource()
            defer { if hasScope { url.stopAccessingSecurityScopedResource() } }
            
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: nil) {
                    for case let fileURL as URL in enumerator {
                        if DocumentConverter.supportedExtensions.contains(fileURL.pathExtension.lowercased()) {
                            collected.append(fileURL)
                        }
                    }
                }
            } else if DocumentConverter.supportedExtensions.contains(url.pathExtension.lowercased()) {
                collected.append(url)
            }
        }
        
        let existingURLs = Set(files.map(\.url))
        let newItems = collected.filter { !existingURLs.contains($0) }.map { FileItem(url: $0) }
        
        withAnimation(.snappy) {
            files.append(contentsOf: newItems)
            if selectedFileID == nil, let first = files.first {
                selectedFileID = first.id
            }
        }
    }
    
    private func loadSelectedDocument() {
        guard let id = selectedFileID,
              let item = files.first(where: { $0.id == id }) else { return }
        
        isLoadingDocument = true
        previewErrorMessage = nil
        currentPageIndex = 0
        
        Task {
            do {
                let doc = try await DocumentConverter.loadAsPDF(from: item.url)
                await MainActor.run {
                    self.previewPDF = doc
                    self.isLoadingDocument = false
                    self.refreshBothPreviews()
                }
            } catch {
                await MainActor.run {
                    self.previewPDF = nil
                    self.originalImage = nil
                    self.scannedImage = nil
                    self.previewErrorMessage = error.localizedDescription
                    self.isLoadingDocument = false
                    self.updateStatus(for: item.id, status: .failed(message: error.localizedDescription))
                }
            }
        }
    }
    
    private func refreshBothPreviews() {
        guard let doc = previewPDF,
              let page = doc.page(at: currentPageIndex) else { return }
        
        let currentSettings = settings
        let previewVariance = currentSettings.rotateVariance * 0.4
        let targetDPI = min(max(currentSettings.dpi, 150), 180)
        let localEngine = engine
        
        Task.detached(priority: .userInitiated) {
            async let orig = localEngine.renderOriginalPreview(page: page, maxDPI: targetDPI)
            var previewSet = currentSettings
            previewSet.dpi = targetDPI
            async let scan = localEngine.renderPreview(page: page, settings: previewSet, randomSeedAngle: previewVariance)
            let (origImg, scanImg) = await (orig, scan)
            
            await MainActor.run {
                self.originalImage = origImg
                self.scannedImage = scanImg
            }
        }
    }
    
    private func refreshScannedPreviewOnly() {
        guard let doc = previewPDF,
              let page = doc.page(at: currentPageIndex) else { return }
        
        var previewSet = settings
        previewSet.dpi = min(max(settings.dpi, 150), 180)
        let previewVariance = settings.rotateVariance * 0.4
        let localEngine = engine
        
        Task.detached(priority: .userInitiated) {
            let scanImg = localEngine.renderPreview(page: page, settings: previewSet, randomSeedAngle: previewVariance)
            await MainActor.run {
                self.scannedImage = scanImg
            }
        }
    }
    
    // MARK: - 批量导出（含原目录同名文件覆盖提示弹窗）
    private func startBatchExport() {
        guard !files.isEmpty, !isBatchRunning else { return }
        
        isBatchRunning = true
        let snapshotSettings = settings
        let targetFiles = files
        let localEngine = engine
        let isMultiFileBatch = targetFiles.count > 1
        
        var authorizedFolders: [URL: URL] = [:]
        // 记录本次批量任务中用户是否勾选了“全部覆盖”或“全部跳过”
        var batchOverwritePolicy: OverwriteDecision? = nil
        
        Task {
            var exportedURLs: [URL] = []
            
            defer {
                for (_, scopedURL) in authorizedFolders {
                    scopedURL.stopAccessingSecurityScopedResource()
                }
            }
            
            for item in targetFiles {
                let parentDir = item.url.deletingLastPathComponent()
                let baseName = item.url.deletingPathExtension().lastPathComponent
                let outFileName = "\(baseName)_scaned.pdf"
                var targetOutURL = (authorizedFolders[parentDir] ?? parentDir).appendingPathComponent(outFileName)
                
                // 1. 先检查目标路径是否已存在同名 _scaned.pdf 文件
                if FileManager.default.fileExists(atPath: targetOutURL.path) {
                    let decision: OverwriteDecision
                    if let globalPolicy = batchOverwritePolicy {
                        decision = globalPolicy
                    } else {
                        decision = await askOverwriteConfirmation(
                            fileName: outFileName,
                            folderName: parentDir.lastPathComponent,
                            showApplyToAll: isMultiFileBatch
                        )
                        if decision == .overwriteAll || decision == .skipAll {
                            batchOverwritePolicy = decision
                        }
                    }
                    
                    if decision == .skipOnce || decision == .skipAll {
                        updateStatus(for: item.id, status: .skipped)
                        continue
                    }
                }
                
                // 2. 开始渲染扫描效果
                updateStatus(for: item.id, status: .processing(progress: 0))
                do {
                    let sourcePDF = try await DocumentConverter.loadAsPDF(from: item.url)
                    let scannedPDF = try await Task.detached(priority: .userInitiated) {
                        try localEngine.processDocument(sourcePDF, settings: snapshotSettings) { progress in
                            Task { @MainActor in
                                self.updateStatus(for: item.id, status: .processing(progress: progress))
                            }
                        }
                    }.value
                    
                    var writeSuccess = scannedPDF.write(to: targetOutURL)
                    
                    // 3. 沙盒环境下首次向原目录写入若缺权限，自动请求该目录授权后再次检测/写入
                    if !writeSuccess {
                        if let grantedDir = await requestWritePermission(forDirectory: parentDir) {
                            _ = grantedDir.startAccessingSecurityScopedResource()
                            authorizedFolders[parentDir] = grantedDir
                            targetOutURL = grantedDir.appendingPathComponent(outFileName)
                            
                            // 拿到目录权限后，若刚发现沙盒外其实已有同名文件且前面未弹过窗，补一次同名检查
                            if FileManager.default.fileExists(atPath: targetOutURL.path), batchOverwritePolicy == nil {
                                let decision = await askOverwriteConfirmation(
                                    fileName: outFileName,
                                    folderName: parentDir.lastPathComponent,
                                    showApplyToAll: isMultiFileBatch
                                )
                                if decision == .overwriteAll || decision == .skipAll {
                                    batchOverwritePolicy = decision
                                }
                                if decision == .skipOnce || decision == .skipAll {
                                    updateStatus(for: item.id, status: .skipped)
                                    continue
                                }
                            }
                            writeSuccess = scannedPDF.write(to: targetOutURL)
                        }
                    }
                    
                    if writeSuccess {
                        exportedURLs.append(targetOutURL)
                        updateStatus(for: item.id, status: .completed(outputURL: targetOutURL))
                    } else {
                        updateStatus(for: item.id, status: .failed(message: "原目录无写入权限"))
                    }
                } catch {
                    updateStatus(for: item.id, status: .failed(message: error.localizedDescription))
                }
            }
            
            isBatchRunning = false
            if !exportedURLs.isEmpty {
                NSWorkspace.shared.activateFileViewerSelecting(exportedURLs)
            }
        }
    }
    
    /// 原生 macOS 同名文件覆盖提示框（支持批量“应用到全部同名文件”复选框）
    @MainActor
    private func askOverwriteConfirmation(fileName: String, folderName: String, showApplyToAll: Bool) -> OverwriteDecision {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "“\(fileName)”已存在，是否要覆盖？"
        alert.informativeText = "文件夹“\(folderName)”中已有同名文件。选择“覆盖”将替换原有文件，选择“跳过”将保留原有文件。"
        alert.addButton(withTitle: "覆盖")
        alert.addButton(withTitle: "跳过")
        
        if showApplyToAll {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "对本次批量导出的所有同名文件执行相同操作"
        }
        
        let response = alert.runModal()
        let applyToAll = alert.suppressionButton?.state == .on
        
        if response == .alertFirstButtonReturn {
            return applyToAll ? .overwriteAll : .overwriteOnce
        } else {
            return applyToAll ? .skipAll : .skipOnce
        }
    }
    
    @MainActor
    private func requestWritePermission(forDirectory dirURL: URL) -> URL? {
        let panel = NSOpenPanel()
        panel.title = "授权写入原文件所在目录"
        panel.message = "沙盒安全限制：请直接点击右下角「授权导出」，允许在原目录 (\(dirURL.lastPathComponent)) 生成 _scaned.pdf"
        panel.prompt = "授权导出"
        panel.directoryURL = dirURL
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        return panel.runModal() == .OK ? panel.url : nil
    }
    
    @MainActor
    private func updateStatus(for id: UUID, status: ProcessStatus) {
        if let idx = files.firstIndex(where: { $0.id == id }) {
            withAnimation(.snappy) {
                files[idx].status = status
            }
        }
    }
}

// MARK: - 子组件 1：交互式原图 vs 扫描件前后滑动对比画布
struct BeforeAfterCanvas: View {
    let originalImage: NSImage
    let scannedImage: NSImage
    let mode: PreviewCompareMode
    @Binding var splitRatio: CGFloat
    
    @State private var isHoveringDivider = false
    
    var body: some View {
        let aspect = max(scannedImage.size.width, 1) / max(scannedImage.size.height, 1)
        
        GeometryReader { geo in
            let availW = geo.size.width
            let availH = geo.size.height
            let fitWidth = max(min(availW, availH * aspect), 1)
            let fitHeight = max(fitWidth / aspect, 1)
            let splitX = fitWidth * splitRatio
            
            ZStack {
                Image(nsImage: scannedImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: fitWidth, height: fitHeight)
                
                if mode == .originalOnly {
                    Image(nsImage: originalImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: fitWidth, height: fitHeight)
                        .transition(.opacity)
                } else if mode == .split {
                    Image(nsImage: originalImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: fitWidth, height: fitHeight)
                        .mask(alignment: .leading) {
                            Rectangle()
                                .frame(width: max(0, splitX), height: fitHeight)
                        }
                    
                    cornerBadges(width: fitWidth, height: fitHeight, splitX: splitX)
                    
                    dividerHandle(height: fitHeight)
                        .offset(x: splitX - fitWidth / 2)
                }
            }
            .frame(width: fitWidth, height: fitHeight)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .shadow(color: .black.opacity(0.22), radius: 18, y: 8)
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5)
            )
            .contentShape(Rectangle())
            .gesture(
                mode == .split ? DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let clamped = min(max(value.location.x / max(fitWidth, 1), 0.02), 0.98)
                        splitRatio = clamped
                    } : nil
            )
            .frame(width: availW, height: availH)
        }
    }
    
    private func cornerBadges(width: CGFloat, height: CGFloat, splitX: CGFloat) -> some View {
        ZStack {
            if splitX > 72 {
                Text("原稿")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(12)
                    .transition(.opacity)
            }
            if width - splitX > 84 {
                Text("扫描效果")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(12)
                    .transition(.opacity)
            }
        }
        .frame(width: width, height: height)
        .allowsHitTesting(false)
    }
    
    private func dividerHandle(height: CGFloat) -> some View {
        ZStack {
            Rectangle()
                .fill(Color.black.opacity(0.25))
                .frame(width: 3, height: height)
            Rectangle()
                .fill(Color.white)
                .frame(width: 1.5, height: height)
            
            ZStack {
                Circle()
                    .fill(.ultraThickMaterial)
                    .frame(width: isHoveringDivider ? 38 : 34, height: isHoveringDivider ? 38 : 34)
                    .shadow(color: .black.opacity(0.28), radius: 6, y: 2)
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.8), lineWidth: 1.5))
                
                Image(systemName: "arrow.left.and.right")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.primary)
            }
        }
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.15)) {
                isHoveringDivider = hovering
            }
            if hovering {
                NSCursor.resizeLeftRight.push()
            } else {
                NSCursor.pop()
            }
        }
    }
}

// MARK: - 子组件 2：现代圆角卡片容器与精细滑块
struct InspectorCard<Content: View>: View {
    let title: String
    let icon: String
    @ViewBuilder let content: Content
    
    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Text(title)
                    .font(.subheadline.weight(.semibold))
            }
            
            VStack(alignment: .leading, spacing: 10) {
                content
            }
            .controlSize(.small)
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }
}

struct ModernSliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil
    let format: String
    var multiplier: Double = 1.0
    
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.primary.opacity(0.85))
                Spacer()
                Text(String(format: format, value * multiplier))
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.primary.opacity(0.06), in: Capsule())
            }
            if let step {
                Slider(value: $value, in: range, step: step)
            } else {
                Slider(value: $value, in: range)
            }
        }
    }
}

// MARK: - 子组件 3：侧边栏精致文件卡片行
struct FileQueueRow: View {
    let item: FileItem
    let onDelete: () -> Void
    @State private var isHovered = false
    
    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(badgeColor.opacity(0.14))
                    .frame(width: 30, height: 30)
                Image(systemName: iconName)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(badgeColor)
            }
            
            VStack(alignment: .leading, spacing: 3) {
                Text(item.fileName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                
                HStack(spacing: 5) {
                    statusIndicator
                    Text(item.status.label)
                        .font(.caption2)
                        .foregroundStyle(statusTextColor)
                        .lineLimit(1)
                }
            }
            
            Spacer(minLength: 4)
            
            if isHovered {
                Button(action: onDelete) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("移除此文件")
                .transition(.opacity)
            } else if case .completed(let outURL) = item.status {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([outURL])
                } label: {
                    Image(systemName: "magnifyingglass.circle.fill")
                        .foregroundStyle(.green)
                }
                .buttonStyle(.plain)
                .help("在访达中查看导出的扫描件")
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }
    
    @ViewBuilder
    private var statusIndicator: some View {
        switch item.status {
        case .pending:
            Circle().fill(Color.secondary.opacity(0.5)).frame(width: 6, height: 6)
        case .processing:
            ProgressView().controlSize(.mini)
        case .completed:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 10)).foregroundStyle(.green)
        case .skipped:
            Image(systemName: "arrow.uturn.right.circle.fill").font(.system(size: 10)).foregroundStyle(.orange)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(.red)
        }
    }
    
    private var badgeColor: Color {
        switch item.fileExtension {
        case "pdf": return .red
        case "docx", "doc", "rtf": return .blue
        default: return .purple
        }
    }
    
    private var iconName: String {
        switch item.fileExtension {
        case "pdf": return "doc.richtext.fill"
        case "docx", "doc", "rtf": return "doc.text.fill"
        default: return "photo.fill"
        }
    }
    
    private var statusTextColor: Color {
        switch item.status {
        case .pending: return .secondary
        case .processing: return .accentColor
        case .completed: return .green
        case .skipped: return .orange
        case .failed: return .red
        }
    }
}

// MARK: - 子组件 4：现代暗纹网格工作台背景
struct CanvasBackgroundView: View {
    var body: some View {
        ZStack {
            Color(nsColor: .underPageBackgroundColor)
                .ignoresSafeArea()
            
            Canvas { context, size in
                let spacing: CGFloat = 22
                let dotSize: CGFloat = 1.4
                let shading = GraphicsContext.Shading.color(.primary.opacity(0.08))
                
                var x: CGFloat = spacing
                while x < size.width {
                    var y: CGFloat = spacing
                    while y < size.height {
                        let rect = CGRect(x: x, y: y, width: dotSize, height: dotSize)
                        context.fill(Path(ellipseIn: rect), with: shading)
                        y += spacing
                    }
                    x += spacing
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
    }
}
