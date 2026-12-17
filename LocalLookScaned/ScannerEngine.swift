import Foundation
import PDFKit
import CoreImage
import CoreImage.CIFilterBuiltins
import AppKit

final class ScannerEngine: @unchecked Sendable {
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    
    /// 渲染未加任何滤镜的原始清晰页面（用于 UI 前后滑动对比，与扫描图尺寸严格 1:1 对齐）
    func renderOriginalPreview(page: PDFPage, maxDPI: Double = 130) -> NSImage? {
        let pageRect = page.bounds(for: .mediaBox)
        let scale = maxDPI / 72.0
        let width = Int(max(pageRect.width * scale, 1))
        let height = Int(max(pageRect.height * scale, 1))
        let targetExtent = CGRect(x: 0, y: 0, width: width, height: height)
        
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        
        ctx.setFillColor(CGColor.white)
        ctx.fill(targetExtent)
        ctx.saveGState()
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -pageRect.origin.x, y: -pageRect.origin.y)
        page.draw(with: .mediaBox, to: ctx)
        ctx.restoreGState()
        
        guard let cgImage = ctx.makeImage() else { return nil }
        return NSImage(cgImage: cgImage, size: pageRect.size)
    }
    
    /// 渲染单页扫描效果用于 UI 实时预览
    func renderPreview(page: PDFPage, settings: ScanSettings, randomSeedAngle: Double? = nil) -> NSImage? {
        var previewSettings = settings
        previewSettings.dpi = min(settings.dpi, 130)
        
        guard let cgImage = processPageToCGImage(page: page, settings: previewSettings, fixedVariance: randomSeedAngle) else {
            return nil
        }
        let pageRect = page.bounds(for: .mediaBox)
        return NSImage(cgImage: cgImage, size: pageRect.size)
    }
    
    /// 转换整份 PDFDocument 为纯图像扫描件
    func processDocument(
        _ sourceDoc: PDFDocument,
        settings: ScanSettings,
        progressHandler: @escaping (Double) -> Void
    ) throws -> PDFDocument {
        let outputDoc = PDFDocument()
        let totalPages = sourceDoc.pageCount
        
        for i in 0..<totalPages {
            try Task.checkCancellation()
            autoreleasepool {
                guard let page = sourceDoc.page(at: i),
                      let cgImage = processPageToCGImage(page: page, settings: settings, fixedVariance: nil) else {
                    return
                }
                
                let pageBounds = page.bounds(for: .mediaBox)
                let finalImage = compressWithJPEG(cgImage: cgImage, pointSize: pageBounds.size, quality: settings.jpegQuality)
                
                if let scannedPage = PDFPage(image: finalImage) {
                    outputDoc.insert(scannedPage, at: outputDoc.pageCount)
                }
            }
            progressHandler(Double(i + 1) / Double(max(totalPages, 1)))
        }
        return outputDoc
    }
    
    // MARK: - Core Image 扫描滤镜核心管线
    private func processPageToCGImage(page: PDFPage, settings: ScanSettings, fixedVariance: Double?) -> CGImage? {
        let pageRect = page.bounds(for: .mediaBox)
        let scale = settings.dpi / 72.0
        let width = Int(max(pageRect.width * scale, 1))
        let height = Int(max(pageRect.height * scale, 1))
        let targetExtent = CGRect(x: 0, y: 0, width: width, height: height)
        
        // 1. 将矢量 PDF 页面光栅化为白底位图
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        
        ctx.setFillColor(CGColor.white)
        ctx.fill(targetExtent)
        ctx.saveGState()
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -pageRect.origin.x, y: -pageRect.origin.y)
        page.draw(with: .mediaBox, to: ctx)
        ctx.restoreGState()
        
        // 可选：绘制页面边缘细微扫描暗框
        if settings.showBorder {
            ctx.setStrokeColor(CGColor(gray: 0.25, alpha: 0.55))
            ctx.setLineWidth(max(1.5, 2.0 * scale / 2.0))
            ctx.stroke(targetExtent.insetBy(dx: 1, dy: 1))
        }
        
        guard let rawCGImage = ctx.makeImage() else { return nil }
        var currentImage = CIImage(cgImage: rawCGImage)
        
        // 2. 进纸器随机倾斜模拟
        let variance = fixedVariance ?? Double.random(in: -settings.rotateVariance...settings.rotateVariance)
        let totalAngleDegrees = settings.baseRotateAngle + variance
        if abs(totalAngleDegrees) > 0.001 {
            let radians = CGFloat(totalAngleDegrees * .pi / 180.0)
            let cx = targetExtent.midX
            let cy = targetExtent.midY
            
            let transform = CGAffineTransform(translationX: cx, y: cy)
                .rotated(by: radians)
                .translatedBy(x: -cx, y: -cy)
            
            let rotated = currentImage.transformed(by: transform)
            let bgColor = settings.showBorder
                ? CIColor(red: 0.88, green: 0.88, blue: 0.88)
                : CIColor(red: 1.0, green: 1.0, blue: 1.0)
            let background = CIImage(color: bgColor).cropped(to: targetExtent)
            currentImage = rotated.composited(over: background).cropped(to: targetExtent)
        }
        
        // 3. 色彩、灰度与碳粉对比度控制
        let colorControls = CIFilter.colorControls()
        colorControls.inputImage = currentImage
        colorControls.saturation = settings.isGrayscale ? 0.0 : 0.85
        colorControls.brightness = Float(settings.brightness)
        colorControls.contrast = Float(settings.contrast)
        if let out = colorControls.outputImage {
            currentImage = out
        }
        
        // 可选：陈旧泛黄纸张色调
        if settings.yellowishPaper {
            let monochrome = CIFilter.colorMatrix()
            monochrome.inputImage = currentImage
            monochrome.rVector = CIVector(x: 1.0, y: 0, z: 0, w: 0)
            monochrome.gVector = CIVector(x: 0, y: 0.98, z: 0, w: 0)
            monochrome.bVector = CIVector(x: 0, y: 0, z: 0.90, w: 0)
            if let out = monochrome.outputImage {
                currentImage = out
            }
        }
        
        // 4. 真实物理纸张微尘与传感器底纹（CIColorClamp 安全裁剪 + 正片叠底，绝不炸白、不盖黑字）
                if settings.noiseLevel > 0.00002 {
                    // 归一化滑块：0.0 ~ 0.005 -> 0.0 ~ 1.0 (对应界面 0% ~ 100%)
                    let normalized = min(max(settings.noiseLevel / 0.005, 0.0), 1.0)
                    
                    let randomGen = CIFilter.randomGenerator()
                    if let rawNoise = randomGen.outputImage?.cropped(to: targetExtent) {
                        // 第一步：将绿色通道提取为 [0, 1] 稀疏脉冲，并用 colorClamp 严格锁死在 [0, 1]，杜绝负数导致曝光爆炸！
                        // normalized = 4%  -> 仅顶峰约 0.3% 的像素产生极浅微粒
                        // normalized = 70% -> 约 5% 的像素产生明显纸张颗粒
                        let activeFraction = 0.002 + pow(normalized, 1.5) * 0.075
                        let threshold = CGFloat(1.0 - activeFraction)
                        let gain: CGFloat = 1.0 / max(1.0 - threshold, 0.001)
                        
                        let extractPeak = CIFilter.colorMatrix()
                        extractPeak.inputImage = rawNoise
                        extractPeak.rVector = CIVector(x: 0, y: gain, z: 0, w: 0)
                        extractPeak.gVector = CIVector(x: 0, y: gain, z: 0, w: 0)
                        extractPeak.bVector = CIVector(x: 0, y: gain, z: 0, w: 0)
                        extractPeak.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
                        extractPeak.biasVector = CIVector(x: -threshold * gain, y: -threshold * gain, z: -threshold * gain, w: 1.0)
                        
                        // 关键修复：强制截断到 [0.0, 1.0]，彻底消灭负浮点值！
                        let clamp = CIFilter.colorClamp()
                        clamp.inputImage = extractPeak.outputImage
                        clamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 1)
                        clamp.maxComponents = CIVector(x: 1, y: 1, z: 1, w: 1)
                        
                        if let safeSpikes = clamp.outputImage?.cropped(to: targetExtent) {
                            // 第二步：轻微高斯柔化，把单像素尖峰揉成柔和的光学微斑（消除 1x1 方块像素感）
                            let blur = CIFilter.gaussianBlur()
                            blur.inputImage = safeSpikes.clampedToExtent()
                            blur.radius = Float(max(0.7, 0.85 * (scale / 2.5)))
                            
                            if let softSpikes = blur.outputImage?.cropped(to: targetExtent) {
                                // 第三步：反转为白底浅灰纹理贴图 (1.0 - spike * strength)
                                // 无噪点处 = 1.0 (正片叠底完全透明无变化)；有微粒处最深也仅压暗 4% ~ 22%，极度温和自然
                                let strength = CGFloat(0.04 + 0.18 * normalized)
                                let toMultiplyMap = CIFilter.colorMatrix()
                                toMultiplyMap.inputImage = softSpikes
                                toMultiplyMap.rVector = CIVector(x: -strength, y: 0, z: 0, w: 0)
                                toMultiplyMap.gVector = CIVector(x: 0, y: -strength, z: 0, w: 0)
                                toMultiplyMap.bVector = CIVector(x: 0, y: 0, z: -strength, w: 0)
                                toMultiplyMap.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
                                toMultiplyMap.biasVector = CIVector(x: 1, y: 1, z: 1, w: 1)
                                
                                // 第四步：正片叠底融合进纸张（黑字保持纯黑，白纸浮现极细微扫描纹理）
                                if let paperGrainMap = toMultiplyMap.outputImage?.cropped(to: targetExtent) {
                                    let multiply = CIFilter.multiplyBlendMode()
                                    multiply.inputImage = paperGrainMap
                                    multiply.backgroundImage = currentImage
                                    if let blended = multiply.outputImage {
                                        currentImage = blended.cropped(to: targetExtent)
                                    }
                                }
                            }
                        }
                    }
                }
        
        // 5. 光学镜头轻微失焦模糊
        if settings.blurRadius > 0.01 {
            let blur = CIFilter.gaussianBlur()
            blur.inputImage = currentImage.clampedToExtent()
            blur.radius = Float(settings.blurRadius * (scale / 2.0))
            if let out = blur.outputImage?.cropped(to: targetExtent) {
                currentImage = out
            }
        }
        
        return ciContext.createCGImage(currentImage, from: targetExtent)
    }
    
    /// 模拟扫描仪 JPEG 有损编码，同时保持原有物理页面尺寸 (72 DPI Points)
    private func compressWithJPEG(cgImage: CGImage, pointSize: NSSize, quality: Double) -> NSImage {
        let bitmapRep = NSBitmapImageRep(cgImage: cgImage)
        guard let jpegData = bitmapRep.representation(
            using: .jpeg,
            properties: [.compressionFactor: quality]
        ), let compressedImage = NSImage(data: jpegData) else {
            return NSImage(cgImage: cgImage, size: pointSize)
        }
        compressedImage.size = pointSize
        return compressedImage
    }
}
