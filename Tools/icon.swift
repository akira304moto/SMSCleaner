// icon.swift — 用代码绘制应用图标，并直接生成 AppIcon.icns（不需要 PNG、sips 或 iconutil）
//
// 编译并运行:
//   swiftc -O Tools/icon.swift -o mkicon -framework Cocoa
//   ./mkicon                 # 生成 ./AppIcon.icns
//   ./mkicon 路径/AppIcon.icns
//
// build.sh 会自动调用它，并把结果放进 SMSCleaner.app。

import Cocoa

// MARK: - 绘制（1024×1024，坐标原点在左下角；设计稿按“左上角为原点”写，用 Y() 换算）

func drawIcon() {
    func Y(_ y: CGFloat) -> CGFloat { 1024 - y }
    func R(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat) -> NSRect {
        NSRect(x: x0, y: Y(y1), width: x1 - x0, height: y1 - y0)
    }
    func P(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x, y: Y(y)) }
    func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
    }
    func shadow(_ dy: CGFloat, _ blur: CGFloat, _ alpha: CGFloat) -> NSShadow {
        let s = NSShadow()
        s.shadowOffset = NSSize(width: 0, height: -dy)
        s.shadowBlurRadius = blur
        s.shadowColor = NSColor.black.withAlphaComponent(alpha)
        return s
    }

    // 1. 圆角方形（superellipse，接近 macOS 的连续圆角）
    let squircle = NSBezierPath()
    let half: CGFloat = 412, n = 5.0
    for i in 0...360 {
        let t = Double(i) / 360 * 2 * Double.pi
        let c = cos(t), s = sin(t)
        let x = 512 + half * CGFloat((c < 0 ? -1 : 1) * pow(abs(c), 2 / n))
        let y = 512 + half * CGFloat((s < 0 ? -1 : 1) * pow(abs(s), 2 / n))
        if i == 0 { squircle.move(to: P(x, y)) } else { squircle.line(to: P(x, y)) }
    }
    squircle.close()

    NSGraphicsContext.saveGraphicsState()
    shadow(12, 28, 0.40).set()
    NSColor.black.setFill()
    squircle.fill()
    NSGraphicsContext.restoreGraphicsState()

    let locations: [CGFloat] = [0, 0.55, 1]
    NSGradient(colors: [rgb(79, 91, 255), rgb(139, 77, 245), rgb(214, 83, 200)],
               atLocations: locations, colorSpace: .sRGB)?
        .draw(in: squircle, angle: -45)

    NSGraphicsContext.saveGraphicsState()
    squircle.addClip()
    NSGradient(starting: NSColor.white.withAlphaComponent(0.20), ending: NSColor.white.withAlphaComponent(0))?
        .draw(in: R(100, 100, 924, 520), angle: -90)          // 顶部高光
    NSGraphicsContext.restoreGraphicsState()

    // 2. 对话气泡
    let bubble = NSBezierPath(roundedRect: R(232, 250, 792, 640), xRadius: 120, yRadius: 120)
    let tail = NSBezierPath()
    tail.move(to: P(300, 610)); tail.line(to: P(282, 764)); tail.line(to: P(468, 632)); tail.close()
    bubble.append(tail)

    NSGraphicsContext.saveGraphicsState()
    shadow(16, 36, 0.28).set()
    NSColor.white.setFill()
    bubble.fill()
    NSGraphicsContext.restoreGraphicsState()

    rgb(196, 200, 244).setFill()
    NSBezierPath(roundedRect: R(320, 340, 700, 384), xRadius: 22, yRadius: 22).fill()
    NSBezierPath(roundedRect: R(320, 424, 500, 468), xRadius: 22, yRadius: 22).fill()

    // 3. 放大镜
    let cx: CGFloat = 640, cy: CGFloat = 548, r: CGFloat = 108
    let ringW: CGFloat = 36, halo: CGFloat = 20, handleW: CGFloat = 52
    let navy = rgb(31, 33, 84), glass = rgb(238, 240, 255)
    let h0 = P(cx + r * 0.707, cy + r * 0.707), h1 = P(cx + 158, cy + 158)

    func handle(width: CGFloat) -> NSBezierPath {
        let p = NSBezierPath()
        p.move(to: h0); p.line(to: h1)
        p.lineWidth = width
        p.lineCapStyle = .round
        return p
    }

    // 白色描边 + 投影
    NSGraphicsContext.saveGraphicsState()
    shadow(14, 28, 0.30).set()
    NSColor.white.setFill(); NSColor.white.setStroke()
    NSBezierPath(ovalIn: R(cx - r - halo, cy - r - halo, cx + r + halo, cy + r + halo)).fill()
    handle(width: handleW + halo * 2).stroke()
    NSGraphicsContext.restoreGraphicsState()

    // 镜片 + 镜框
    glass.setFill()
    NSBezierPath(ovalIn: R(cx - r, cy - r, cx + r, cy + r)).fill()
    navy.setStroke()
    let ring = NSBezierPath(ovalIn: R(cx - r + ringW / 2, cy - r + ringW / 2, cx + r - ringW / 2, cy + r - ringW / 2))
    ring.lineWidth = ringW
    ring.stroke()

    // 手柄
    navy.setStroke()
    handle(width: handleW).stroke()

    // 镜片内的小高光
    let arc = NSBezierPath()
    for (i, deg) in stride(from: 205.0, through: 245.0, by: 4.0).enumerated() {
        let a = deg * Double.pi / 180
        let pt = P(cx + (r - 48) * CGFloat(cos(a)), cy + (r - 48) * CGFloat(sin(a)))
        if i == 0 { arc.move(to: pt) } else { arc.line(to: pt) }
    }
    arc.lineWidth = 12
    arc.lineCapStyle = .round
    arc.lineJoinStyle = .round
    NSColor.white.setStroke()
    arc.stroke()
}

// MARK: - 位图 / PNG

func makeBitmap(_ px: Int) -> NSBitmapImageRep {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
        fatalError("无法创建 \(px)x\(px) 位图")
    }
    return rep
}

func render(into rep: NSBitmapImageRep, _ body: () -> Void) {
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { fatalError("无法创建绘图上下文") }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    ctx.imageInterpolation = .high
    NSColor.clear.set()
    NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh).fill(using: .copy)   // 先清成全透明
    body()
    NSGraphicsContext.restoreGraphicsState()
}

func pngData(_ rep: NSBitmapImageRep) -> Data {
    guard let d = rep.representation(using: .png, properties: [:]) else { fatalError("PNG 编码失败") }
    return d
}

// MARK: - 生成 .icns

_ = NSApplication.shared      // 初始化 AppKit（命令行下绘图需要）

let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.icns"

// 先在 1024 下完整绘制一次（阴影按 1024 渲染），其余尺寸由它高质量缩小，避免小尺寸阴影过糊
let master = makeBitmap(1024)
render(into: master) { drawIcon() }

var cache: [Int: Data] = [1024: pngData(master)]
func png(at px: Int) -> Data {
    if let d = cache[px] { return d }
    let rep = makeBitmap(px)
    render(into: rep) { master.draw(in: NSRect(x: 0, y: 0, width: px, height: px)) }
    let d = pngData(rep)
    cache[px] = d
    return d
}

func be32(_ v: UInt32) -> Data {
    var b = v.bigEndian
    return Data(bytes: &b, count: 4)
}

// icns 类型码 -> 像素尺寸（含 @2x）
let chunks: [(String, Int)] = [
    ("icp4", 16), ("icp5", 32), ("icp6", 64),
    ("ic07", 128), ("ic08", 256), ("ic09", 512), ("ic10", 1024),
    ("ic11", 32), ("ic12", 64), ("ic13", 256), ("ic14", 512),
]

var body = Data()
for (type, px) in chunks {
    let p = png(at: px)
    body.append(type.data(using: .ascii)!)
    body.append(be32(UInt32(p.count + 8)))
    body.append(p)
}
var icns = Data("icns".utf8)
icns.append(be32(UInt32(body.count + 8)))
icns.append(body)

do {
    try icns.write(to: URL(fileURLWithPath: outPath))
    print("已生成 \(outPath)（\(icns.count / 1024) KB）")
} catch {
    print("写入失败：\(error)")
    exit(1)
}
