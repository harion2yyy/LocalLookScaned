import Foundation
import CoreGraphics

struct ScanSettings: Equatable, Codable {
    // 默认参数已设为「高清彩扫」标准
    var isGrayscale: Bool = false         // 默认彩色扫描
    var yellowishPaper: Bool = false      // 默认不泛黄
    var brightness: Double = 0.01         // 曝光亮度 (-0.25 ~ 0.25)
    var contrast: Double = 1.12           // 碳粉对比度 (0.8 ~ 2.5)
    var blurRadius: Double = 0.25         // 镜头微失焦 (0 ~ 1.8)
    var noiseLevel: Double = 0.0005       // 极微弱传感器底噪 (0.0000 ~ 0.0050)
    var baseRotateAngle: Double = 0.12    // 基础倾斜角 (-0.40° ~ +0.40°)
    var rotateVariance: Double = 0.15     // 每页随机浮动 (0.00° ~ 0.50°, 步进 0.05°)
    var showBorder: Bool = true           // 保留扫描仪边缘暗框
    var dpi: Double = 250                 // 高清彩扫默认 250 DPI
    var jpegQuality: Double = 0.85        // 高清 JPG 压缩质量
    
    // MARK: - UserDefaults 自动持久化
    private static let storageKey = "LocalLookScaned.SavedScanSettings.v1"
    
    /// 启动时读取上次保存的参数；若首次运行无记录，则使用「高清彩扫」默认值
    static func loadSaved() -> ScanSettings {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(ScanSettings.self, from: data) else {
            return ScanSettings()
        }
        return decoded
    }
    
    /// 参数变动时实时保存
    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}

enum ProcessStatus: Equatable {
    case pending
    case processing(progress: Double)
    case completed(outputURL: URL)
    case skipped
    case failed(message: String)
    
    var label: String {
        switch self {
        case .pending: return "等待处理"
        case .processing(let p): return "处理中 \(Int(p * 100))%"
        case .completed: return "已完成"
        case .skipped: return "已跳过（保留原文件）"
        case .failed(let msg): return "失败: \(msg)"
        }
    }
}

struct FileItem: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    var status: ProcessStatus = .pending
    
    var fileName: String { url.lastPathComponent }
    var fileExtension: String { url.pathExtension.lowercased() }
}
