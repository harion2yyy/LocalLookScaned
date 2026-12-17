import Foundation
import PDFKit
import AppKit
import WebKit

enum ConverterError: LocalizedError {
    case unsupportedFormat(String)
    case readFailed
    case missingJSBundle(String)
    case conversionFailed(String)
    
    var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let ext): return "不支持的文件格式: .\(ext)"
        case .readFailed: return "无法读取源文件数据"
        case .missingJSBundle(let name): return "App 内未找到 \(name)，请检查 Xcode -> Build Phases -> Copy Bundle Resources"
        case .conversionFailed(let reason): return "文档解析失败: \(reason)"
        }
    }
}

actor DocumentConverter {
    static let supportedExtensions: Set<String> = [
        "pdf", "docx", "doc", "rtf", "txt", "png", "jpg", "jpeg", "tiff"
    ]
    
    static func loadAsPDF(from url: URL) async throws -> PDFDocument {
        let hasScope = url.startAccessingSecurityScopedResource()
        defer {
            if hasScope { url.stopAccessingSecurityScopedResource() }
        }
        
        let ext = url.pathExtension.lowercased()
        
        switch ext {
        case "pdf":
            guard let doc = PDFDocument(url: url) else { throw ConverterError.readFailed }
            return doc
            
        case "png", "jpg", "jpeg", "tiff":
            guard let image = NSImage(contentsOf: url),
                  let page = PDFPage(image: image) else {
                throw ConverterError.readFailed
            }
            let doc = PDFDocument()
            doc.insert(page, at: 0)
            return doc
            
        case "docx":
            let docxData = try Data(contentsOf: url)
            return try await DocxOfflineRenderer.render(docxData: docxData)
            
        case "doc", "rtf", "txt":
            return try await renderLegacyTextToPDF(url: url)
            
        default:
            throw ConverterError.unsupportedFormat(ext)
        }
    }
    
    /// 纯内存 CoreText 分页渲染 .rtf / .txt / 旧版 .doc（不依赖 NSPrintOperation，绝不卡死）
    @MainActor
    private static func renderLegacyTextToPDF(url: URL) throws -> PDFDocument {
        let attrString = try NSAttributedString(url: url, options: [:], documentAttributes: nil)
        let pageSize = CGSize(width: 595.28, height: 841.89) // A4
        let margin: CGFloat = 48
        let textRect = CGRect(
            x: margin,
            y: margin,
            width: pageSize.width - margin * 2,
            height: pageSize.height - margin * 2
        )
        
        let pdfData = NSMutableData()
        var mediaBox = CGRect(origin: .zero, size: pageSize)
        guard let consumer = CGDataConsumer(data: pdfData as CFMutableData),
              let pdfContext = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw ConverterError.conversionFailed("无法创建 PDF 上下文")
        }
        
        let framesetter = CTFramesetterCreateWithAttributedString(attrString as CFAttributedString)
        var currentIndex = 0
        let totalLength = attrString.length
        
        while currentIndex < totalLength || currentIndex == 0 {
            pdfContext.beginPDFPage(nil)
            pdfContext.setFillColor(CGColor.white)
            pdfContext.fill(mediaBox)
            
            let path = CGPath(rect: textRect, transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(currentIndex, 0), path, nil)
            CTFrameDraw(frame, pdfContext)
            pdfContext.endPDFPage()
            
            let visibleRange = CTFrameGetVisibleStringRange(frame)
            if visibleRange.length == 0 { break }
            currentIndex += visibleRange.length
        }
        
        pdfContext.closePDF()
        guard let doc = PDFDocument(data: pdfData as Data), doc.pageCount > 0 else {
            throw ConverterError.conversionFailed("文本转 PDF 为空")
        }
        return doc
    }
}

// MARK: - 离线 docx-preview.js + WKWebView.createPDF 高速分页引擎
@MainActor
final class DocxOfflineRenderer: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    
    // 关键修复 1：全局活跃池强引用持有正在渲染的实例，彻底防止 async 挂起期间被 ARC 提前销毁导致永久卡死
    private static var activeRenderers: Set<DocxOfflineRenderer> = []
    
    static func render(docxData: Data) async throws -> PDFDocument {
        let renderer = DocxOfflineRenderer(docxData: docxData)
        activeRenderers.insert(renderer)
        defer { activeRenderers.remove(renderer) }
        return try await renderer.execute()
    }
    
    private let docxData: Data
    private var webView: WKWebView?
    private var offscreenWindow: NSWindow?
    private var continuation: CheckedContinuation<PDFDocument, Error>?
    private var timeoutTask: Task<Void, Never>?
    private let callbackHandlerName = "docxRenderHandler"
    
    private init(docxData: Data) {
        self.docxData = docxData
        super.init()
    }
    
    private func execute() async throws -> PDFDocument {
        guard let jszipURL = Bundle.main.url(forResource: "jszip.min", withExtension: "js") else {
            throw ConverterError.missingJSBundle("jszip.min.js")
        }
        guard let docxPreviewURL = Bundle.main.url(forResource: "docx-preview.min", withExtension: "js") else {
            throw ConverterError.missingJSBundle("docx-preview.min.js")
        }
        
        let jszipCode = try String(contentsOf: jszipURL, encoding: .utf8)
        let docxPreviewCode = try String(contentsOf: docxPreviewURL, encoding: .utf8)
        
        let userContent = WKUserContentController()
        // 使用弱代理包装防止 WKUserContentController 强引用循环
        userContent.add(WeakScriptMessageHandler(target: self), name: callbackHandlerName)
        
        let config = WKWebViewConfiguration()
        config.userContentController = userContent
        config.websiteDataStore = .nonPersistent()
        
        let initRect = NSRect(x: 0, y: 0, width: 900, height: 1200)
        let wv = WKWebView(frame: initRect, configuration: config)
        wv.navigationDelegate = self
        self.webView = wv
        
        let hiddenWin = NSWindow(
            contentRect: NSRect(x: -12000, y: -12000, width: initRect.width, height: initRect.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        hiddenWin.isReleasedWhenClosed = false
        hiddenWin.alphaValue = 0.0
        hiddenWin.ignoresMouseEvents = true
        hiddenWin.contentView = wv
        hiddenWin.orderBack(nil)
        self.offscreenWindow = hiddenWin
        
        // 直接把 jszip 与 docx-preview 内联拼进 HTML <script>，确保 100% 按顺序同步加载完毕
        let htmlTemplate = """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8">
        <style>
            * { box-sizing: border-box; }
            html, body {
                margin: 0 !important;
                padding: 0 !important;
                background: #ffffff !important;
                overflow: visible !important;
            }
            #container .docx-wrapper {
                background: #ffffff !important;
                padding: 0 !important;
                margin: 0 !important;
                display: flex !important;
                flex-direction: column !important;
                align-items: flex-start !important;
            }
            #container section.docx {
                box-shadow: none !important;
                margin: 0 !important;
                background: #ffffff !important;
            }
        </style>
        <script>\(jszipCode)</script>
        <script>\(docxPreviewCode)</script>
        </head>
        <body>
            <div id="container"></div>
            <script>
            window.renderBase64Docx = async function(base64Str) {
                try {
                    if (typeof JSZip === 'undefined' || typeof docx === 'undefined') {
                        throw new Error("JSZip 或 docx-preview 脚本未成功加载");
                    }
                    const binaryStr = atob(base64Str);
                    const len = binaryStr.length;
                    const bytes = new Uint8Array(len);
                    for (let i = 0; i < len; i++) {
                        bytes[i] = binaryStr.charCodeAt(i);
                    }
                    
                    const container = document.getElementById('container');
                    await docx.renderAsync(bytes.buffer, container, null, {
                        className: "docx",
                        inWrapper: true,
                        ignoreWidth: false,
                        ignoreHeight: false,
                        ignoreFonts: false,
                        breakPages: true,
                        ignoreLastRenderedPageBreak: false,
                        experimental: true,
                        useBase64URL: true
                    });
                    
                    // 等待内嵌图片解码（单张最多等 3 秒防止坏图卡死）
                    const imgs = Array.from(document.images);
                    await Promise.all(imgs.map(img => {
                        if (img.complete) return Promise.resolve();
                        return new Promise(resolve => {
                            const timer = setTimeout(resolve, 3000);
                            img.onload = img.onerror = () => { clearTimeout(timer); resolve(); };
                        });
                    }));
                    
                    // 精确采集每一个分页 section.docx 的像素坐标矩形
                    const sections = Array.from(container.querySelectorAll('section.docx'));
                    const pageRects = sections.map(sec => {
                        const r = sec.getBoundingClientRect();
                        return {
                            x: r.left + window.scrollX,
                            y: r.top + window.scrollY,
                            width: Math.max(r.width, 100),
                            height: Math.max(r.height, 100)
                        };
                    });
                    
                    // 若某些精简文档未生成 section，则取整个容器尺寸兜底并按 A4 高度切片
                    if (pageRects.length === 0) {
                        const fullW = Math.max(container.scrollWidth, 794);
                        const fullH = Math.max(container.scrollHeight, 1123);
                        const pageH = fullW * (841.89 / 595.28);
                        for (let y = 0; y < fullH; y += pageH) {
                            pageRects.push({ x: 0, y: y, width: fullW, height: Math.min(pageH, fullH - y) });
                        }
                    }
                    
                    const totalWidth = Math.max(...pageRects.map(p => p.x + p.width), 800);
                    const totalHeight = Math.max(...pageRects.map(p => p.y + p.height), 1123);
                    
                    window.webkit.messageHandlers.\(callbackHandlerName).postMessage({
                        status: "success",
                        totalWidth: totalWidth,
                        totalHeight: totalHeight,
                        pages: pageRects
                    });
                } catch (err) {
                    window.webkit.messageHandlers.\(callbackHandlerName).postMessage({
                        status: "error",
                        message: err ? (err.stack || err.toString()) : "Unknown JS Error"
                    });
                }
            };
            </script>
        </body>
        </html>
        """
        
        return try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            
            // 20 秒超时兜底保护，绝不允许无限转圈卡死 UI
            self.timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                self?.finish(with: .failure(ConverterError.conversionFailed("渲染超时（20s），请检查 .docx 文件是否损坏")))
            }
            
            wv.loadHTMLString(htmlTemplate, baseURL: nil)
        }
    }
    
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let base64String = docxData.base64EncodedString()
        // 使用 callAsyncJavaScript 安全传参，避免超大 .docx 字符串拼接导致 JS 语法栈溢出！
        let script = "await window.renderBase64Docx(b64);"
        webView.callAsyncJavaScript(
            script,
            arguments: ["b64": base64String],
            in: nil,
            in: .page
        ) { [weak self] result in
            if case .failure(let error) = result {
                self?.finish(with: .failure(ConverterError.conversionFailed("JS 执行失败: \(error.localizedDescription)")))
            }
        }
    }
    
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(with: .failure(error))
    }
    
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == callbackHandlerName,
              let body = message.body as? [String: Any],
              let status = body["status"] as? String else { return }
        
        if status == "error" {
            let errMsg = body["message"] as? String ?? "未知 JS 渲染错误"
            finish(with: .failure(ConverterError.conversionFailed(errMsg)))
            return
        }
        
        let totalWidth = body["totalWidth"] as? CGFloat ?? 794
        let totalHeight = body["totalHeight"] as? CGFloat ?? 1123
        let rawPages = body["pages"] as? [[String: Any]] ?? []
        
        var rects: [CGRect] = []
        for dict in rawPages {
            if let x = dict["x"] as? CGFloat,
               let y = dict["y"] as? CGFloat,
               let w = dict["width"] as? CGFloat,
               let h = dict["height"] as? CGFloat {
                rects.append(CGRect(x: x, y: y, width: w, height: h))
            }
        }
        
        Task { @MainActor in
            await capturePagesAsPDF(totalWidth: totalWidth, totalHeight: totalHeight, pageRects: rects)
        }
    }
    
    /// 关键修复 2：使用 WKWebView 原生异步 createPDF 按每页矩形直接抓取合成多页 PDF，无需虚拟打印机，永不死锁
    private func capturePagesAsPDF(totalWidth: CGFloat, totalHeight: CGFloat, pageRects: [CGRect]) async {
        guard let webView, let offscreenWindow else {
            finish(with: .failure(ConverterError.conversionFailed("WebView 已释放")))
            return
        }
        
        // 将离屏窗口与 WebView 撑开至完整文档尺寸，确保每一页都在视口内被完整光栅/矢量化
        let fullSize = NSSize(width: ceil(totalWidth), height: ceil(totalHeight))
        offscreenWindow.setContentSize(fullSize)
        webView.frame = NSRect(origin: .zero, size: fullSize)
        
        // 等待 80ms 让 WebKit 更新视口布局
        try? await Task.sleep(nanoseconds: 80_000_000)
        
        let mergedPDF = PDFDocument()
        
        for rect in pageRects {
            let pdfConfig = WKPDFConfiguration()
            pdfConfig.rect = rect
            do {
                let singlePageData = try await webView.pdf(configuration: pdfConfig)
                if let singleDoc = PDFDocument(data: singlePageData),
                   let page = singleDoc.page(at: 0) {
                    mergedPDF.insert(page, at: mergedPDF.pageCount)
                }
            } catch {
                finish(with: .failure(ConverterError.conversionFailed("截取 PDF 页面失败: \(error.localizedDescription)")))
                return
            }
        }
        
        if mergedPDF.pageCount > 0 {
            finish(with: .success(mergedPDF))
        } else {
            finish(with: .failure(ConverterError.conversionFailed("未生成任何有效 PDF 页面")))
        }
    }
    
    private func finish(with result: Result<PDFDocument, Error>) {
        timeoutTask?.cancel()
        timeoutTask = nil
        
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: callbackHandlerName)
        webView?.navigationDelegate = nil
        webView = nil
        offscreenWindow?.contentView = nil
        offscreenWindow?.close()
        offscreenWindow = nil
        
        guard let cont = continuation else { return }
        continuation = nil
        switch result {
        case .success(let doc): cont.resume(returning: doc)
        case .failure(let err): cont.resume(throwing: err)
        }
    }
}

/// 弱引用消息转发器，避免 WKUserContentController 造成内存泄漏
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}
