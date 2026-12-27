import AppKit
import ApplicationServices
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import CPMDiveCore
import CPMDivePlatform
import CPMDiveRuntime

/// 单个检测到的高速运动目标（归一化在游戏画布 ROI 的网格坐标系内）。
public struct FruitTrackBlob: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var radius: Double
    public var pixelCount: Int
    public var isBomb: Bool

    public init(x: Double, y: Double, radius: Double, pixelCount: Int, isBomb: Bool) {
        self.x = x
        self.y = y
        self.radius = radius
        self.pixelCount = pixelCount
        self.isBomb = isBomb
    }
}

/// 本地视觉追踪引擎输出的单次挥刀路径（归一化画布坐标 `[0, 1]`）。
public struct FruitSlashPlan: Equatable, Sendable {
    public var startX: Double
    public var startY: Double
    public var endX: Double
    public var endY: Double
    public var fruitCount: Int
    public var avoidedBombCount: Int

    public init(
        startX: Double,
        startY: Double,
        endX: Double,
        endY: Double,
        fruitCount: Int,
        avoidedBombCount: Int
    ) {
        self.startX = startX
        self.startY = startY
        self.endX = endX
        self.endY = endY
        self.fruitCount = fruitCount
        self.avoidedBombCount = avoidedBombCount
    }
}

/// 纯本地低延迟像素视觉追踪器（零云端往返、零第三方依赖、完全可离线单测）：
/// - 对 `BGRA8` 紧凑帧做动态背景建模 + 帧间差分，天然过滤静止 UI（分数/按钮/生命值）与全屏切场闪烁；
/// - 基于饱和度与亮度分离高饱和彩色水果与暗色低饱和炸弹；
/// - 跨帧速度估计 + 提前量预测（默认 55ms）抵消采集与挥刀物理延迟；
/// - 几何线段碰撞避障：宁可漏切一颗水果，绝不穿过炸弹安全半径。
public struct FruitMotionTracker: Sendable {
    public struct Config: Sendable {
        /// 预测提前量（秒）：抵消抓帧队列与挥刀前半段耗时。
        public var leadSeconds: Double
        /// 刀锋单侧延伸长度（归一化画布比例，确保 Canvas 识别为有效滑动）。
        public var slashHalfLength: Double
        /// 炸弹额外安全缓冲半径（归一化画布比例）。
        public var bombSafetyMargin: Double
        /// 有效目标最小网格像素数（滤除压缩噪点）。
        public var minBlobPixels: Int
        /// 全屏切场/闪烁过滤比例（运动像素占比超过该值时重置背景不误切）。
        public var sceneFlashRatio: Double
        /// 同目标跨帧最大匹配距离（归一化画布比例）。
        public var maxMatchDistance: Double

        public init(
            leadSeconds: Double = 0.055,
            slashHalfLength: Double = 0.078,
            bombSafetyMargin: Double = 0.105,
            minBlobPixels: Int = 8,
            sceneFlashRatio: Double = 0.38,
            maxMatchDistance: Double = 0.22
        ) {
            self.leadSeconds = leadSeconds
            self.slashHalfLength = slashHalfLength
            self.bombSafetyMargin = bombSafetyMargin
            self.minBlobPixels = minBlobPixels
            self.sceneFlashRatio = sceneFlashRatio
            self.maxMatchDistance = maxMatchDistance
        }
    }

    public struct FrameAnalysis: Equatable, Sendable {
        public var fruits: [FruitTrackBlob]
        public var bombs: [FruitTrackBlob]
        public var slash: FruitSlashPlan?
        public var skippedAsFlash: Bool

        public init(
            fruits: [FruitTrackBlob],
            bombs: [FruitTrackBlob],
            slash: FruitSlashPlan?,
            skippedAsFlash: Bool
        ) {
            self.fruits = fruits
            self.bombs = bombs
            self.slash = slash
            self.skippedAsFlash = skippedAsFlash
        }
    }

    private struct PreviousFruit: Sendable {
        var x: Double
        var y: Double
        var timestamp: Double
    }

    private struct TrackedBomb: Sendable {
        var x: Double
        var y: Double
        var vx: Double
        var vy: Double
        var radius: Double
        var timestamp: Double
        var stationaryFrames: Int
    }

    private struct RecentSlash: Sendable {
        var startX: Double
        var startY: Double
        var endX: Double
        var endY: Double
        var timestamp: Double
    }

    public let config: Config
    private var width: Int = 0
    private var height: Int = 0
    private var prevRGB: [UInt8] = []
    private var bgRGB: [Float] = []
    private var frameCount: Int = 0
    private var previousFruits: [PreviousFruit] = []
    private var previousBombs: [TrackedBomb] = []
    private var recentSlashes: [RecentSlash] = []

    public init(config: Config = Config()) {
        self.config = config
    }

    /// 记录一次刚刚实际挥出的刀路，用于在随后 280ms 内屏蔽同一轨迹附近的刀光残影与裂开碎片。
    public mutating func recordExecutedSlash(_ slash: FruitSlashPlan, at timestamp: Double) {
        recentSlashes.append(RecentSlash(
            startX: slash.startX,
            startY: slash.startY,
            endX: slash.endX,
            endY: slash.endY,
            timestamp: timestamp
        ))
        recentSlashes.removeAll { timestamp - $0.timestamp > 0.32 }
    }

    /// 输入一帧 `BGRA8` 紧凑像素（长度须为 `width * height * 4`）与单调时间戳（秒），返回检测目标与最优安全挥刀路径。
    public mutating func processFrame(
        bgra: [UInt8],
        width: Int,
        height: Int,
        timestamp: Double
    ) -> FrameAnalysis {
        let count = width * height
        guard width >= 16, height >= 16, bgra.count >= count * 4 else {
            return FrameAnalysis(fruits: [], bombs: [], slash: nil, skippedAsFlash: false)
        }

        if self.width != width || self.height != height || prevRGB.count != count * 3 {
            self.width = width
            self.height = height
            self.prevRGB = [UInt8](repeating: 0, count: count * 3)
            self.bgRGB = [Float](repeating: 0, count: count * 3)
            self.frameCount = 0
            self.previousFruits = []
            self.previousBombs = []
        }

        if frameCount == 0 {
            for idx in 0..<count {
                let s = idx * 4
                let d = idx * 3
                let b = bgra[s]
                let g = bgra[s + 1]
                let r = bgra[s + 2]
                prevRGB[d] = r
                prevRGB[d + 1] = g
                prevRGB[d + 2] = b
                bgRGB[d] = Float(r)
                bgRGB[d + 1] = Float(g)
                bgRGB[d + 2] = Float(b)
            }
            frameCount = 1
            return FrameAnalysis(fruits: [], bombs: [], slash: nil, skippedAsFlash: false)
        }

        // 标记分类：0=背景/静止，1=高饱和彩色运动水果，2=运动中的暗色低饱和炸弹种子。
        var labels = [UInt8](repeating: 0, count: count)
        // 暗色前景像素掩码（比背景明显更暗且低饱和）：只有与运动炸弹种子或上一帧已知炸弹轨迹连通时才被吞并为实心炸弹，
        // 从而彻底消灭静止暗色 UI / 深木纹阴影产生的常驻幽灵假炸弹。
        var darkFgMask = [Bool](repeating: false, count: count)
        var motionCount = 0
        let bgAlpha: Float = frameCount < 8 ? 0.18 : 0.05

        for idx in 0..<count {
            let s = idx * 4
            let d = idx * 3
            let b = Int(bgra[s])
            let g = Int(bgra[s + 1])
            let r = Int(bgra[s + 2])

            let frameDiff = abs(r - Int(prevRGB[d]))
                + abs(g - Int(prevRGB[d + 1]))
                + abs(b - Int(prevRGB[d + 2]))
            let bgDiff = abs(Float(r) - bgRGB[d])
                + abs(Float(g) - bgRGB[d + 1])
                + abs(Float(b) - bgRGB[d + 2])

            prevRGB[d] = UInt8(r)
            prevRGB[d + 1] = UInt8(g)
            prevRGB[d + 2] = UInt8(b)

            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let sat = maxC - minC
            let luma = (r * 3 + g * 6 + b) / 10
            let bgLuma = (bgRGB[d] * 3 + bgRGB[d + 1] * 6 + bgRGB[d + 2]) * 0.1
            let isDarkMetal = luma <= 92 && sat <= 40
            let isDarkForeground = luma <= 82 && sat <= 36 && bgDiff >= 24 && Float(luma) <= bgLuma - 14

            // 水果要求帧间变化（排除静止 UI）且显著偏离背景（彻底消除物体飞走后露出背景的“幽灵尾影”）。
            let isMoving = frameDiff >= 20 && bgDiff >= 30
            let isDarkMovingSeed = isDarkMetal && frameDiff >= 16 && bgDiff >= 20
            if isDarkMovingSeed {
                motionCount += 1
                labels[idx] = 2
                darkFgMask[idx] = true
            } else if isMoving {
                motionCount += 1
                if sat >= 34 && luma >= 40 && luma <= 240 {
                    // 仅接受真正彩色的水果像素，严格剔除亮白色刀光（sat <= 18）与灰暗炸弹球体。
                    labels[idx] = 1
                }
            } else if isDarkForeground {
                darkFgMask[idx] = true
                // 正常慢速背景更新（约 0.8s 收敛），避免开局切场后的静止阴影永远残留；真正飞过的炸弹在运动播种阶段会被完整锁定。
                bgRGB[d] += (Float(r) - bgRGB[d]) * 0.035
                bgRGB[d + 1] += (Float(g) - bgRGB[d + 1]) * 0.035
                bgRGB[d + 2] += (Float(b) - bgRGB[d + 2]) * 0.035
            } else {
                // 仅用静止像素缓慢更新背景模型，防止飞过的水果把背景拉脏。
                bgRGB[d] += (Float(r) - bgRGB[d]) * bgAlpha
                bgRGB[d + 1] += (Float(g) - bgRGB[d + 1]) * bgAlpha
                bgRGB[d + 2] += (Float(b) - bgRGB[d + 2]) * bgAlpha
            }
        }

        frameCount += 1

        // 切场/过场全屏剧变时重置背景并不误挥刀。
        if Double(motionCount) / Double(count) > config.sceneFlashRatio {
            for idx in 0..<count {
                let d = idx * 3
                bgRGB[d] = Float(prevRGB[d])
                bgRGB[d + 1] = Float(prevRGB[d + 1])
                bgRGB[d + 2] = Float(prevRGB[d + 2])
            }
            previousFruits = []
            previousBombs = []
            return FrameAnalysis(fruits: [], bombs: [], slash: nil, skippedAsFlash: true)
        }

        // 先对炸弹做「运动边缘播种 + 上一帧已知炸弹顶点续播 → 连通填充整颗实心黑球」，并记录确认炸弹像素掩码。
        var visited = [Bool](repeating: false, count: count)
        var confirmedBombMask = [Bool](repeating: false, count: count)
        var queue = [Int]()
        queue.reserveCapacity(256)
        var fruits: [FruitTrackBlob] = []
        var bombs: [FruitTrackBlob] = []
        let maxBlobPixels = Int(Double(count) * 0.16)
        let invW = 1.0 / Double(width)
        let invH = 1.0 / Double(height)

        // 为上一帧已知且未长久静止的炸弹（160ms 内且连续静止 <= 4 帧）在预测位置附近补播暗色前景种子，
        // 既确保炸弹到达抛物线顶点短瞬悬停时不丢失，又保证静止 UI 暗块 5 帧后立即淘汰绝不永生自激。
        for prev in previousBombs {
            let age = timestamp - prev.timestamp
            guard age > 0, age <= 0.16, prev.stationaryFrames <= 4 else { continue }
            let px = prev.x + prev.vx * age
            let py = prev.y + prev.vy * age
            let cx = Int((px * Double(width)).rounded())
            let cy = Int((py * Double(height)).rounded())
            let rGrid = max(3, Int((max(prev.radius, 0.055) * Double(max(width, height))).rounded()))
            let x0 = max(0, cx - rGrid)
            let x1 = min(width - 1, cx + rGrid)
            let y0 = max(0, cy - rGrid)
            let y1 = min(height - 1, cy + rGrid)
            guard x0 <= x1, y0 <= y1 else { continue }
            for y in y0...y1 {
                let row = y * width
                for x in x0...x1 {
                    let idx = row + x
                    if darkFgMask[idx] && labels[idx] == 0 {
                        labels[idx] = 2
                    }
                }
            }
        }

        // 第一遍 BFS：从所有炸弹种子（labels == 2）出发，连通吞并整颗实心黑球（labels == 2 || darkFgMask）。
        for start in 0..<count {
            if labels[start] != 2 || visited[start] { continue }
            visited[start] = true
            queue.removeAll(keepingCapacity: true)
            queue.append(start)

            var head = 0
            var sumX = 0.0
            var sumY = 0.0
            var minX = width
            var maxX = 0
            var minY = height
            var maxY = 0
            var pixelCount = 0

            while head < queue.count {
                let cur = queue[head]
                head += 1
                let cx = cur % width
                let cy = cur / width
                sumX += Double(cx)
                sumY += Double(cy)
                if cx < minX { minX = cx }
                if cx > maxX { maxX = cx }
                if cy < minY { minY = cy }
                if cy > maxY { maxY = cy }
                pixelCount += 1

                if cx > 0 {
                    let nb = cur - 1
                    if !visited[nb] && (labels[nb] == 2 || darkFgMask[nb]) {
                        visited[nb] = true
                        queue.append(nb)
                    }
                }
                if cx + 1 < width {
                    let nb = cur + 1
                    if !visited[nb] && (labels[nb] == 2 || darkFgMask[nb]) {
                        visited[nb] = true
                        queue.append(nb)
                    }
                }
                if cy > 0 {
                    let nb = cur - width
                    if !visited[nb] && (labels[nb] == 2 || darkFgMask[nb]) {
                        visited[nb] = true
                        queue.append(nb)
                    }
                }
                if cy + 1 < height {
                    let nb = cur + width
                    if !visited[nb] && (labels[nb] == 2 || darkFgMask[nb]) {
                        visited[nb] = true
                        queue.append(nb)
                    }
                }
            }

            let minBombPixels = max(6, config.minBlobPixels - 2)
            guard pixelCount >= minBombPixels, pixelCount <= maxBlobPixels else { continue }
            let boxW = max(1, maxX - minX + 1)
            let boxH = max(1, maxY - minY + 1)
            // 排除极细长暗色阴影条（如 UI 边框/窗口边沿）。
            let aspect = Double(max(boxW, boxH)) / Double(min(boxW, boxH))
            guard aspect <= 3.2 else { continue }

            for idx in queue {
                confirmedBombMask[idx] = true
            }
            let centerX = (sumX / Double(pixelCount) + 0.5) * invW
            let centerY = (sumY / Double(pixelCount) + 0.5) * invH
            let spanW = Double(boxW) * invW
            let spanH = Double(boxH) * invH
            let radius = max(0.05, min(0.16, max(spanW, spanH) * 0.56))
            bombs.append(FruitTrackBlob(
                x: centerX,
                y: centerY,
                radius: radius,
                pixelCount: pixelCount,
                isBomb: true
            ))
        }

        // 第二遍 BFS：聚类彩色运动水果（labels == 1），并将紧附确认炸弹像素的红叉/火花升级为炸弹。
        for start in 0..<count {
            if labels[start] != 1 || visited[start] { continue }
            visited[start] = true
            queue.removeAll(keepingCapacity: true)
            queue.append(start)

            var head = 0
            var sumX = 0.0
            var sumY = 0.0
            var minX = width
            var maxX = 0
            var minY = height
            var maxY = 0
            var pixelCount = 0

            while head < queue.count {
                let cur = queue[head]
                head += 1
                let cx = cur % width
                let cy = cur / width
                sumX += Double(cx)
                sumY += Double(cy)
                if cx < minX { minX = cx }
                if cx > maxX { maxX = cx }
                if cy < minY { minY = cy }
                if cy > maxY { maxY = cy }
                pixelCount += 1

                if cx > 0 {
                    let nb = cur - 1
                    if !visited[nb] && labels[nb] == 1 {
                        visited[nb] = true
                        queue.append(nb)
                    }
                }
                if cx + 1 < width {
                    let nb = cur + 1
                    if !visited[nb] && labels[nb] == 1 {
                        visited[nb] = true
                        queue.append(nb)
                    }
                }
                if cy > 0 {
                    let nb = cur - width
                    if !visited[nb] && labels[nb] == 1 {
                        visited[nb] = true
                        queue.append(nb)
                    }
                }
                if cy + 1 < height {
                    let nb = cur + width
                    if !visited[nb] && labels[nb] == 1 {
                        visited[nb] = true
                        queue.append(nb)
                    }
                }
            }

            guard pixelCount >= config.minBlobPixels, pixelCount <= maxBlobPixels else { continue }

            let boxW = max(1, maxX - minX + 1)
            let boxH = max(1, maxY - minY + 1)
            let aspect = Double(max(boxW, boxH)) / Double(min(boxW, boxH))
            let fillRatio = Double(pixelCount) / Double(boxW * boxH)

            // 完整水果必须具备相对紧凑形态：剔除细长刀光拖尾（aspect > 2.6）与松散飞溅碎屑（fillRatio < 0.30）。
            if aspect > 2.6 || fillRatio < 0.30 {
                continue
            }

            let centerX = (sumX / Double(pixelCount) + 0.5) * invW
            let centerY = (sumY / Double(pixelCount) + 0.5) * invH
            let spanW = Double(boxW) * invW
            let spanH = Double(boxH) * invH
            let radius = max(0.03, min(0.18, max(spanW, spanH) * 0.58))

            // 炸弹伪装剥离：若彩色团块周边（外扩 5 格）紧邻已确认的实心黑炸弹像素，
            // 说明这是炸弹身上的红色 X 标志或顶部燃烧火花，直接升级为炸弹绝不可当作水果！
            let pad = 5
            let rx0 = max(0, minX - pad)
            let rx1 = min(width - 1, maxX + pad)
            let ry0 = max(0, minY - pad)
            let ry1 = min(height - 1, maxY + pad)
            var darkCount = 0
            var areaCount = 0
            for y in ry0...ry1 {
                let row = y * width
                for x in rx0...rx1 {
                    areaCount += 1
                    if confirmedBombMask[row + x] {
                        darkCount += 1
                    }
                }
            }
            if areaCount > 0, Double(darkCount) / Double(areaCount) >= 0.12 {
                bombs.append(FruitTrackBlob(
                    x: centerX,
                    y: centerY,
                    radius: max(radius, 0.06),
                    pixelCount: pixelCount + darkCount,
                    isBomb: true
                ))
                continue
            }

            fruits.append(FruitTrackBlob(
                x: centerX,
                y: centerY,
                radius: radius,
                pixelCount: pixelCount,
                isBomb: false
            ))
        }

        // 炸弹跨帧追踪 + 速度估计 + 220ms 短期记忆（防止炸弹在顶点/暗木纹处单帧漏检，并提前封锁未来 50–100ms 轨迹）。
        var trackedBombs: [TrackedBomb] = []
        var usedPrevBombs = Set<Int>()
        for bomb in bombs {
            var bestIdx: Int?
            var bestDist = max(0.24, config.maxMatchDistance)
            for (idx, prev) in previousBombs.enumerated() where !usedPrevBombs.contains(idx) {
                let dt = timestamp - prev.timestamp
                guard dt > 0.005, dt < 0.25 else { continue }
                let predX = prev.x + prev.vx * dt
                let predY = prev.y + prev.vy * dt
                let dist = min(hypot(bomb.x - prev.x, bomb.y - prev.y), hypot(bomb.x - predX, bomb.y - predY))
                if dist < bestDist {
                    bestDist = dist
                    bestIdx = idx
                }
            }
            var vx = 0.0
            var vy = 0.0
            var stationaryFrames = 0
            if let idx = bestIdx {
                usedPrevBombs.insert(idx)
                let prev = previousBombs[idx]
                let dt = max(0.01, timestamp - prev.timestamp)
                let moved = hypot(bomb.x - prev.x, bomb.y - prev.y)
                vx = max(-3.5, min(3.5, (bomb.x - prev.x) / dt))
                vy = max(-3.5, min(3.5, (bomb.y - prev.y) / dt))
                stationaryFrames = moved < 0.008 ? (prev.stationaryFrames + 1) : 0
            }
            // 连续 6 帧（~180ms）原地纹丝不动的暗块一定是静止 UI / 阴影，直接淘汰不留作幽灵炸弹。
            guard stationaryFrames <= 5 else { continue }
            trackedBombs.append(TrackedBomb(
                x: bomb.x,
                y: bomb.y,
                vx: vx,
                vy: vy,
                radius: max(bomb.radius, 0.055),
                timestamp: timestamp,
                stationaryFrames: stationaryFrames
            ))
        }
        // 保留 220ms 内本帧未再次匹配到的已知运动炸弹（外推其当前位置），防单帧隐身导致挥刀撞上。
        for (idx, prev) in previousBombs.enumerated() where !usedPrevBombs.contains(idx) {
            let age = timestamp - prev.timestamp
            guard age > 0, age <= 0.22, prev.stationaryFrames <= 3 else { continue }
            let ex = prev.x + prev.vx * age
            let ey = prev.y + prev.vy * age
            guard ex >= -0.08, ex <= 1.08, ey >= -0.08, ey <= 1.08 else { continue }
            trackedBombs.append(TrackedBomb(
                x: prev.x,
                y: prev.y,
                vx: prev.vx,
                vy: prev.vy,
                radius: prev.radius,
                timestamp: prev.timestamp,
                stationaryFrames: prev.stationaryFrames
            ))
        }
        if trackedBombs.count > 10 {
            trackedBombs = Array(trackedBombs.prefix(10))
        }
        previousBombs = trackedBombs

        // 剥离所有紧贴已知炸弹球壳/引信（< bomb.radius + 0.065）的彩色团块（如燃烧引信火花、红叉贴图）；
        // 距离稍远的独立水果保留给后续几何避障层（0/50/100ms 轨迹 + bombSafetyMargin）严格判安全。
        if !trackedBombs.isEmpty && !fruits.isEmpty {
            fruits.removeAll { fruit in
                trackedBombs.contains { bomb in
                    let age = max(0.0, timestamp - bomb.timestamp)
                    let bx0 = bomb.x + bomb.vx * age
                    let by0 = bomb.y + bomb.vy * age
                    let threshold = bomb.radius + 0.065
                    return hypot(fruit.x - bx0, fruit.y - by0) < threshold
                }
            }
        }

        // 限制最大候选数量（按面积降序），保持每帧规划恒定微秒级。
        fruits.sort { $0.pixelCount > $1.pixelCount }
        bombs.sort { $0.pixelCount > $1.pixelCount }
        if fruits.count > 8 { fruits = Array(fruits.prefix(8)) }
        if bombs.count > 8 { bombs = Array(bombs.prefix(8)) }

        // 清理过期的近期挥刀屏蔽记录。
        recentSlashes.removeAll { timestamp - $0.timestamp > 0.28 }

        // 两帧连续追踪确认 + 速度外推：仅对连续两帧匹配成功且速度合理的真实移动水果下刀，杜绝单帧噪点与刀光自激。
        var confirmedTargets: [(x: Double, y: Double, vx: Double, vy: Double, radius: Double, pixels: Int)] = []
        var usedPrev = Set<Int>()
        for fruit in fruits {
            // 若该团块落在刚刚挥刀的轨迹附近（280ms 内），视为刀光残影或切开的碎块，直接跳过不追砍。
            let nearRecentSlash = recentSlashes.contains { slash in
                Self.distancePointToSegment(
                    px: fruit.x, py: fruit.y,
                    ax: slash.startX, ay: slash.startY,
                    bx: slash.endX, by: slash.endY
                ) < 0.11
            }
            if nearRecentSlash { continue }

            var bestIdx: Int?
            var bestDist = config.maxMatchDistance
            for (idx, prev) in previousFruits.enumerated() where !usedPrev.contains(idx) {
                let dt = timestamp - prev.timestamp
                guard dt > 0.005, dt < 0.22 else { continue }
                let dist = hypot(fruit.x - prev.x, fruit.y - prev.y)
                if dist < bestDist {
                    bestDist = dist
                    bestIdx = idx
                }
            }
            guard let idx = bestIdx else { continue }
            usedPrev.insert(idx)
            let prev = previousFruits[idx]
            let dt = max(0.01, timestamp - prev.timestamp)
            let vx = max(-3.5, min(3.5, (fruit.x - prev.x) / dt))
            let vy = max(-3.5, min(3.5, (fruit.y - prev.y) / dt))
            let speed = hypot(vx, vy)
            // 允许抛物线最高点低速悬停水果（>= 0.012）与高速抛出水果（<= 5.0），仅滤除完全静止或跨屏瞬移。
            guard speed >= 0.012, speed <= 5.0 else { continue }
            let px = clamp01(fruit.x + vx * config.leadSeconds)
            let py = clamp01(fruit.y + vy * config.leadSeconds)
            confirmedTargets.append((px, py, vx, vy, fruit.radius, fruit.pixelCount))
        }

        // 优先抢救正在下落且靠近底边的水果（防漏切掉命），其次再按面积降序处理。
        confirmedTargets.sort { a, b in
            let scoreA = (a.vy > 0.05 ? 2.0 : 0.0) + a.y * 1.8 + min(1.0, Double(a.pixels) / 140.0)
            let scoreB = (b.vy > 0.05 ? 2.0 : 0.0) + b.y * 1.8 + min(1.0, Double(b.pixels) / 140.0)
            return scoreA > scoreB
        }

        previousFruits = fruits.map { PreviousFruit(x: $0.x, y: $0.y, timestamp: timestamp) }

        let slash = planSafeSlash(targets: confirmedTargets, trackedBombs: trackedBombs, timestamp: timestamp)
        return FrameAnalysis(fruits: fruits, bombs: bombs, slash: slash, skippedAsFlash: false)
    }

    /// 规划一条尽量连切且严格避开所有炸弹当前及未来 100ms 运动轨迹安全缓冲半径的挥刀线段。
    private func planSafeSlash(
        targets: [(x: Double, y: Double, vx: Double, vy: Double, radius: Double, pixels: Int)],
        trackedBombs: [TrackedBomb],
        timestamp: Double
    ) -> FruitSlashPlan? {
        guard !targets.isEmpty else { return nil }

        // 1. 优先尝试连切相邻的两颗水果（形成 Combo）；场上有炸弹时额外增加 +0.02 安全余量。
        if targets.count >= 2 {
            let comboExtraMargin = trackedBombs.isEmpty ? 0.0 : 0.02
            for i in 0..<min(targets.count, 5) {
                for j in (i + 1)..<min(targets.count, 6) {
                    let a = targets[i]
                    let b = targets[j]
                    let dist = hypot(b.x - a.x, b.y - a.y)
                    guard dist >= 0.04, dist <= 0.44 else { continue }
                    let dx = (b.x - a.x) / dist
                    let dy = (b.y - a.y) / dist
                    let ext = min(0.065, config.slashHalfLength * 0.8)
                    let sx = clamp01(a.x - dx * ext)
                    let sy = clamp01(a.y - dy * ext)
                    let ex = clamp01(b.x + dx * ext)
                    let ey = clamp01(b.y + dy * ext)
                    if isSegmentSafeFromBombs(sx: sx, sy: sy, ex: ex, ey: ey, trackedBombs: trackedBombs, timestamp: timestamp, extraMargin: comboExtraMargin) {
                        return FruitSlashPlan(
                            startX: sx, startY: sy, endX: ex, endY: ey,
                            fruitCount: 2, avoidedBombCount: trackedBombs.count
                        )
                    }
                }
            }
        }

        // 2. 单颗目标挥刀：尝试 4 个切入角度（垂直运动方向、双对角线、水平、竖直），任一严格安全即出刀。
        for target in targets {
            let speed = hypot(target.vx, target.vy)
            var angles: [(Double, Double)] = []
            if speed > 0.08 {
                let ux = target.vx / speed
                let uy = target.vy / speed
                angles.append((-uy, ux))
            }
            angles.append((0.707, -0.707))
            angles.append((0.707, 0.707))
            angles.append((1.0, 0.0))
            angles.append((0.0, 1.0))

            for (dx, dy) in angles {
                let half = max(config.slashHalfLength, target.radius * 1.35)
                let sx = clamp01(target.x - dx * half)
                let sy = clamp01(target.y - dy * half)
                let ex = clamp01(target.x + dx * half)
                let ey = clamp01(target.y + dy * half)
                if isSegmentSafeFromBombs(sx: sx, sy: sy, ex: ex, ey: ey, trackedBombs: trackedBombs, timestamp: timestamp, extraMargin: 0.0) {
                    return FruitSlashPlan(
                        startX: sx, startY: sy, endX: ex, endY: ey,
                        fruitCount: 1, avoidedBombCount: trackedBombs.count
                    )
                }
            }
        }

        return nil
    }

    private func isSegmentSafeFromBombs(
        sx: Double, sy: Double, ex: Double, ey: Double,
        trackedBombs: [TrackedBomb],
        timestamp: Double,
        extraMargin: Double
    ) -> Bool {
        // 同时检查炸弹在当前时刻、+50ms（挥刀中段）与 +100ms（挥刀收尾）三个位置的禁区，宁可漏切一颗水果也绝不撞炸弹。
        let horizons = [0.0, 0.05, 0.10]
        for bomb in trackedBombs {
            let age = max(0.0, timestamp - bomb.timestamp)
            let safeRadius = max(bomb.radius, 0.055) + config.bombSafetyMargin + extraMargin
            for horizon in horizons {
                let dt = age + horizon
                let bx = bomb.x + bomb.vx * dt
                let by = bomb.y + bomb.vy * dt
                if Self.distancePointToSegment(px: bx, py: by, ax: sx, ay: sy, bx: ex, by: ey) < safeRadius {
                    return false
                }
            }
        }
        return true
    }

    /// 计算点 `(px, py)` 到线段 `AB` 的最短欧氏距离。
    public static func distancePointToSegment(
        px: Double, py: Double,
        ax: Double, ay: Double,
        bx: Double, by: Double
    ) -> Double {
        let abx = bx - ax
        let aby = by - ay
        let lenSq = abx * abx + aby * aby
        if lenSq <= 1e-12 {
            return hypot(px - ax, py - ay)
        }
        let t = max(0.0, min(1.0, ((px - ax) * abx + (py - ay) * aby) / lenSq))
        let projX = ax + t * abx
        let projY = ay + t * aby
        return hypot(px - projX, py - projY)
    }

    private func clamp01(_ value: Double) -> Double {
        max(0.03, min(0.97, value))
    }
}

/// 切水果本地 30fps 高频视觉追踪快通道：
/// 绕过云端规划器 3–5s 往返延迟，直接用 `ScreenCaptureKit` 帧流 + `FruitMotionTracker` + `CGEvent` 极速挥刀；
/// 任何真人鼠标移动、按键、切窗或停止指令都会在毫秒内释放左键并安全退出。
public enum FruitSlicerFastPathPipeline: Sendable {
    public struct Outcome: Equatable, Sendable {
        public enum Status: String, Equatable, Sendable {
            case succeeded
            case cancelled
            case failed
        }

        public var status: Status
        public var slashCount: Int
        public var userInterrupted: Bool
        public var message: String

        public init(status: Status, slashCount: Int, userInterrupted: Bool = false, message: String) {
            self.status = status
            self.slashCount = slashCount
            self.userInterrupted = userInterrupted
            self.message = message
        }
    }

    /// 切水果 30fps 本地视觉追踪开关（默认开启，可通过 `defaults write com.cpmdive.app CPMDive.experimental.fruitSlicerFastPath -bool false` 关闭）。
    public static let experimentalDefaultsKey = "CPMDive.experimental.fruitSlicerFastPath"
    public static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: experimentalDefaultsKey) as? Bool ?? true
    }

    /// 识别切水果/切西瓜类实时动作游戏指令（排除卸载/删除/关闭/介绍以及内部仅导航指令，杜绝递归套娃）。
    public static func matches(_ request: String) -> Bool {
        let lower = request.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lower.isEmpty else { return false }
        let exclusions = [
            "卸载", "删除", "关闭", "退出", "介绍", "攻略", "是什么", "怎么玩",
            "不要玩", "别玩", "仅打开", "只打开",
            "uninstall", "delete", "close", "quit", "do not play", "stop immediately",
        ]
        if exclusions.contains(where: { lower.contains($0) }) {
            return false
        }
        let keywords = ["切水果", "切西瓜", "水果忍者", "fruit ninja", "fruit slicer", "slice fruit", "fruit slice", "cut fruit"]
        return keywords.contains { lower.contains($0) }
    }

    /// 判断窗口标题是否属于搜索引擎结果页或空白标签页（绝不能误判为已进入游戏画布）。
    public static func isSearchOrBlankPageTitle(_ windowTitle: String?) -> Bool {
        let title = (windowTitle ?? "").lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return true }
        let searchMarkers = [
            "google 搜索", "google search", "百度一下", "百度搜索", "- bing", "bing 搜索",
            "duckduckgo", "搜索结果", "新标签页", "new tab", "start page", "起始页",
        ]
        return searchMarkers.contains { title.contains($0) }
    }

    /// 判断是否需要先由规划器看一眼屏幕完成打开游戏 / 点击开始 / 划开 RETRY 水果开局。
    /// 仅当用户明确说“继续切/直接切”且当前已在非搜索游戏页时跳过；其余情况（如“玩一局”“帮我切水果”）一律先看图确认开局。
    public static func needsInitialNavigation(request: String, frontWindowTitle: String?, frontBundleID: String?) -> Bool {
        let lower = request.lowercased()
        if isSearchOrBlankPageTitle(frontWindowTitle) {
            return true
        }
        let asksDirectResumeOnly = ["继续切", "直接切", "直接开切", "直接快速", "keep slicing", "resume slicing"].contains { lower.contains($0) }
        let title = (frontWindowTitle ?? "").lowercased()
        let alreadyOnFruitGame = ["切水果", "水果忍者", "fruit", "ninja", "slice"].contains { title.contains($0) }
        if asksDirectResumeOnly && alreadyOnFruitGame {
            return false
        }
        return true
    }

    /// 构造前置“打开/开局即交棒”导航提示词，避免包含会误触发持续游戏验收门或递归快通道的词条。
    public static func buildNavigationGoal(request: String, chinese: Bool) -> String {
        let asksChrome = request.lowercased().contains("谷歌") || request.lowercased().contains("chrome")
        let browserHint = asksChrome ? "用 Google Chrome " : ""
        return chinese
            ? "仅打开并开始游戏（不要玩）：查看当前屏幕。1) 若未打开切水果游戏，\(browserHint)打开网页切水果游戏进入画布（勿停在搜索结果页）；2) 若停在开始界面、主菜单或结算页（有 Play/Start/开始/RETRY/重玩 按钮，或蓝色圆环里需要划开的开始/RETRY 水果），请点击开始按钮或用 drag 划过那个开始/RETRY 水果让游戏开局（绝不碰 QUIT 或炸弹），划完该开始/RETRY 水果后请在同一轮紧跟输出 done，不要再额外多等一轮；3) 若画布里已经在飞水果对局中，直接输出 done。不要玩。"
            : "Navigation and start only (do not play): inspect the screen. 1) If Fruit Ninja/Slicer is not open, open a playable web game page (not search results); 2) If on title/menu/game-over screen (Start/Play/RETRY button or rotating start/retry fruit ring), click Start or drag across the Start/RETRY fruit (never touch QUIT/bomb) and immediately emit done in the same round without waiting another round; 3) If fruits are already flying, emit done immediately. Do not play."
    }

    /// 运行切水果本地高频视觉追踪快通道。
    public static func run(
        request: String,
        locale: String,
        input: any InputDriver,
        onStatus: (@Sendable (String) async -> Void)? = nil,
        onLog: (@Sendable (String) -> Void)? = nil,
        navigateToTargetPage: (@Sendable (String) async -> WebNavigationOutcome)? = nil,
        isExecutionStillAuthorized: (@Sendable () async -> Bool)? = nil,
        maxDurationSeconds: Double = 120,
        idleStopSeconds: Double = 12.0
    ) async -> Outcome {
        let zh = locale.lowercased().hasPrefix("zh")

        guard CGPreflightScreenCaptureAccess() else {
            return Outcome(
                status: .failed,
                slashCount: 0,
                message: zh ? "切水果快通道需要屏幕录制权限。" : "Fruit slicer fast-path needs Screen Recording permission."
            )
        }

        // 1. 如当前不在游戏页面且请求要求打开网页/游戏，先由导航子回合打开游戏页面。
        let initialFront = await MainActor.run { Self.frontWindowContext() }
        let shouldNav = needsInitialNavigation(request: request, frontWindowTitle: initialFront?.windowTitle, frontBundleID: initialFront?.bundleID)
        onLog?("fruit-slicer start nav=\(shouldNav) front=\(initialFront?.bundleID ?? "none")")
        if shouldNav, let navigateToTargetPage {
            await onStatus?(zh ? "正在查看画面并开始切水果游戏…" : "Checking screen to start Fruit Slicer…")
            let navGoal = buildNavigationGoal(request: request, chinese: zh)
            let navOutcome = await navigateToTargetPage(navGoal)
            onLog?("fruit-slicer nav finished outcome=\(navOutcome)")
            if navOutcome == .cancelled || Task.isCancelled {
                return Outcome(status: .cancelled, slashCount: 0, userInterrupted: false, message: zh ? "已取消打开切水果页面。" : "Fruit slicer navigation cancelled.")
            }
            if let auth = isExecutionStillAuthorized, !(await auth()) {
                onLog?("fruit-slicer abort: unauthorized after nav")
                return Outcome(status: .cancelled, slashCount: 0, userInterrupted: false, message: zh ? "已停止切水果任务。" : "Fruit slicer stopped.")
            }
            try? await Task.sleep(for: .milliseconds(350))
            // 核验导航后是否真的离开了搜索结果页进入具体游戏页；若超时/失败但已到达游戏页，仍无缝切入 30fps 快通道。
            let afterNavFront = await MainActor.run { Self.frontWindowContext() }
            if navOutcome != .succeeded, isSearchOrBlankPageTitle(afterNavFront?.windowTitle) {
                onLog?("fruit-slicer abort: still on search/blank page title=\(afterNavFront?.windowTitle ?? "nil")")
                return Outcome(
                    status: .failed,
                    slashCount: 0,
                    userInterrupted: false,
                    message: zh ? "网页仍停留在搜索结果页，尚未点进切水果游戏画布；你可以点进游戏开始后再说「帮我切水果」。" : "Still on search results page; open the game canvas and start, then say slice fruit."
                )
            }
        }

        // 2. 锁定前台游戏窗口与安全画布 ROI（扣掉顶部标签栏/标题栏与边缘，防止误划系统控件）。
        guard let targetWindow = await MainActor.run(body: { Self.frontWindowContext() }) else {
            onLog?("fruit-slicer abort: no front game window")
            return Outcome(
                status: .failed,
                slashCount: 0,
                message: zh ? "未找到前台游戏窗口，请先将切水果窗口置于前台。" : "No active game window found."
            )
        }
        let targetPID = targetWindow.pid
        let roi = targetWindow.canvasROI

        // 3. 启动本地 30fps ScreenCaptureKit 流（排除自身浮层，零磁盘/零云端往返）。
        let frameStream: AsyncStream<RawBGRAFrame>
        let stopStream: @Sendable () async -> Void
        do {
            (frameStream, stopStream) = try await startLowLatencyCaptureStream(roi: roi)
        } catch {
            return Outcome(
                status: .failed,
                slashCount: 0,
                message: zh ? "无法启动高频画面捕捉：\(error.localizedDescription)" : "Failed to start capture: \(error.localizedDescription)"
            )
        }

        // 4. 启动真人接管监听：Esc/点击/按键 1 次立即刹停；mouseMoved 需 350ms 内连续 >= 6 次真实移动，避免挥刀期间系统微颤误停。
        final class StopFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var _stoppedByUser = false
            private var _reason = ""
            func markUserStop(_ reason: String) {
                lock.withLock {
                    _stoppedByUser = true
                    _reason = reason
                }
            }
            var stoppedByUser: Bool { lock.withLock { _stoppedByUser } }
            var reason: String { lock.withLock { _reason } }
        }
        let stopFlag = StopFlag()
        let activityWatcher = Task {
            var recentMoveTimes: [ContinuousClock.Instant] = []
            for await event in input.userActivity {
                switch event {
                case .escapePressed:
                    stopFlag.markUserStop("escape")
                    return
                case .mouseClicked:
                    stopFlag.markUserStop("mouseClicked")
                    return
                case .keyPressed:
                    stopFlag.markUserStop("keyPressed")
                    return
                case .mouseMoved:
                    let now = ContinuousClock.now
                    recentMoveTimes.append(now)
                    recentMoveTimes.removeAll { now - $0 > .milliseconds(350) }
                    if recentMoveTimes.count >= 6 {
                        stopFlag.markUserStop("mouseMoved")
                        return
                    }
                }
            }
        }

        defer {
            activityWatcher.cancel()
            Task { await stopStream() }
        }

        await onStatus?(zh ? "切水果快通道运行中（30fps 本地追踪 · 晃动鼠标或按 Esc 停止）" : "Fruit slicer fast-path active (30fps · shake mouse or press Esc to stop)")
        onLog?("fruit-slicer stream started roi=\(Int(roi.origin.x)),\(Int(roi.origin.y)),\(Int(roi.size.width))x\(Int(roi.size.height)) pid=\(targetPID)")

        var tracker = FruitMotionTracker()
        var frameCountTotal = 0
        var fruitFrameCount = 0
        var bombFrameCount = 0
        var slashCount = 0
        var avoidedBombsTotal = 0
        var lastSlashAt = ContinuousClock.now - .seconds(1)
        var lastFruitSeenAt = ContinuousClock.now
        let startedAt = ContinuousClock.now
        var stoppedReason: Outcome.Status = .succeeded
        var stoppedByRealUser = false
        var stopLogReason = "idle"
        var stopDetail = zh ? "游戏画面已静止，自动收刀。" : "Board became idle."

        for await frame in frameStream {
            if Task.isCancelled || stopFlag.stoppedByUser {
                stoppedReason = .cancelled
                stoppedByRealUser = stopFlag.stoppedByUser
                stopLogReason = stopFlag.stoppedByUser ? "user:\(stopFlag.reason)" : "taskCancelled"
                stopDetail = zh ? "检测到你的接管/停止操作，已立即收刀。" : "Stopped immediately on user input."
                break
            }
            if let auth = isExecutionStillAuthorized, !(await auth()) {
                stoppedReason = .cancelled
                stopLogReason = "unauthorized"
                stopDetail = zh ? "任务已停止。" : "Task stopped."
                break
            }
            // 前台窗口切换时立即刹停，防止误划其他软件。
            let frontPID = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier }
            if frontPID != targetPID {
                stoppedReason = .cancelled
                stopLogReason = "focusLost"
                stopDetail = zh ? "游戏窗口已切走，已安全停刀。" : "Game window lost focus; stopped safely."
                break
            }

            let now = ContinuousClock.now
            if now - startedAt >= .seconds(maxDurationSeconds) {
                stopLogReason = "maxDuration"
                stopDetail = zh ? "已连续切水果 \(Int(maxDurationSeconds)) 秒，自动收刀。" : "Reached session duration limit."
                break
            }

            frameCountTotal += 1
            let analysis = tracker.processFrame(
                bgra: frame.bgra,
                width: frame.width,
                height: frame.height,
                timestamp: frame.timestamp
            )
            if !analysis.fruits.isEmpty { fruitFrameCount += 1 }
            if !analysis.bombs.isEmpty { bombFrameCount += 1 }

            if !analysis.fruits.isEmpty {
                lastFruitSeenAt = now
            } else if slashCount > 0, now - lastFruitSeenAt >= .seconds(idleStopSeconds) {
                stopLogReason = "idleAfterSlashes"
                stopDetail = zh ? "画布已静止 \(Int(idleStopSeconds)) 秒（可能已结束），共挥刀 \(slashCount) 次。" : "Game idle; completed \(slashCount) slashes."
                break
            } else if slashCount == 0, now - startedAt >= .seconds(max(18.0, idleStopSeconds + 6.0)) {
                stopLogReason = "noFruitsDetected"
                stopDetail = zh ? "未检测到飞出的水果（请确认游戏已点击开始）。" : "No moving fruits detected."
                break
            }

            // 冷却 85ms 后允许下一刀（每秒可出 ~8–9 刀清掉多颗同时抛出的水果，同时由 280ms 刀路屏蔽防止追砍残影）。
            guard let slash = analysis.slash, now - lastSlashAt >= .milliseconds(85) else {
                continue
            }

            // 映射回屏幕全局坐标并执行 ~28ms 极速挥刀。
            let startPt = Point(
                x: roi.origin.x + slash.startX * roi.size.width,
                y: roi.origin.y + slash.startY * roi.size.height
            )
            let endPt = Point(
                x: roi.origin.x + slash.endX * roi.size.width,
                y: roi.origin.y + slash.endY * roi.size.height
            )

            let executed = await performFastSlash(
                from: startPt,
                to: endPt,
                input: input,
                shouldAbort: { Task.isCancelled || stopFlag.stoppedByUser }
            )
            if executed {
                tracker.recordExecutedSlash(slash, at: frame.timestamp)
                slashCount += 1
                avoidedBombsTotal += slash.avoidedBombCount
                lastSlashAt = ContinuousClock.now
                if slashCount == 1 || slashCount % 8 == 0 {
                    let badge = zh
                        ? "切水果快通道 · 已挥刀 \(slashCount) 次"
                        : "Fruit slicer · \(slashCount) slashes"
                    await onStatus?(badge)
                }
            }
        }

        await stopStream()
        onLog?("fruit-slicer finished status=\(stoppedReason.rawValue) reason=\(stopLogReason) frames=\(frameCountTotal) fruitFrames=\(fruitFrameCount) bombFrames=\(bombFrameCount) slashes=\(slashCount) avoidedBombs=\(avoidedBombsTotal)")
        let finalMessage: String
        if stoppedReason == .cancelled {
            finalMessage = slashCount > 0
                ? (zh ? "\(stopDetail) 本轮共挥刀 \(slashCount) 次。" : "\(stopDetail) Slashed \(slashCount) times.")
                : stopDetail
        } else {
            finalMessage = zh
                ? "\(stopDetail) 本轮共挥刀 \(slashCount) 次（避让炸弹判定 \(avoidedBombsTotal) 次）。"
                : "\(stopDetail) Total slashes: \(slashCount)."
        }
        return Outcome(status: stoppedReason, slashCount: slashCount, userInterrupted: stoppedByRealUser, message: finalMessage)
    }

    // MARK: - 极速挥刀执行（~28ms，异常必抬键）

    private static func performFastSlash(
        from start: Point,
        to end: Point,
        input: any InputDriver,
        shouldAbort: () -> Bool
    ) async -> Bool {
        guard !shouldAbort() else { return false }
        var mouseIsDown = false
        var lastPoint = start
        do {
            try await input.execute(.moveMouse(to: start))
            try await input.execute(.mouseDown(button: .left, at: start))
            mouseIsDown = true
            let steps = 6
            for i in 1...steps {
                if shouldAbort() {
                    try? await input.execute(.mouseUp(button: .left, at: lastPoint))
                    return false
                }
                let t = Double(i) / Double(steps)
                let pt = Point(
                    x: start.x + (end.x - start.x) * t,
                    y: start.y + (end.y - start.y) * t
                )
                lastPoint = pt
                try await input.execute(.moveMouse(to: pt))
                try? await Task.sleep(for: .milliseconds(4))
            }
            try await input.execute(.mouseUp(button: .left, at: end))
            mouseIsDown = false
            return true
        } catch {
            if mouseIsDown {
                try? await input.execute(.mouseUp(button: .left, at: lastPoint))
            }
            return false
        }
    }

    // MARK: - 前台游戏画布 ROI 读取

    private struct FrontWindowContext: Sendable {
        var pid: pid_t
        var bundleID: String?
        var windowTitle: String?
        var canvasROI: CGRect
    }

    @MainActor
    private static func frontWindowContext() -> FrontWindowContext? {
        guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
        let bundleID = front.bundleIdentifier
        let axApp = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 0.12)
        var winRef: CFTypeRef?
        var windowTitle: String?
        var rawRect: CGRect?

        var nestedCanvasRect: CGRect?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
           let winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() {
            let win = unsafeDowncast(winRef, to: AXUIElement.self)
            var titleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef) == .success {
                windowTitle = titleRef as? String
            }
            if let rect = axElementFrame(win), rect.width >= 200, rect.height >= 200 {
                rawRect = rect
                if bundleID.map(AXPageContentReader.isBrowserBundleID) ?? false {
                    nestedCanvasRect = findEmbeddedGameCanvasRect(in: win, windowRect: rect)
                }
            }
        }

        if let canvas = nestedCanvasRect {
            // 嵌套游戏 iframe / 画布边界，内缩 8pt 避开边框，彻底隔离 Poki/4399 侧边栏与广告。
            let roi = canvas.insetBy(dx: min(10, canvas.width * 0.015), dy: min(10, canvas.height * 0.02))
            return FrontWindowContext(pid: front.processIdentifier, bundleID: bundleID, windowTitle: windowTitle, canvasROI: roi)
        }

        let bounds = rawRect ?? {
            let main = CGDisplayBounds(CGMainDisplayID())
            return CGRect(
                x: main.origin.x + main.width * 0.12,
                y: main.origin.y + main.height * 0.14,
                width: main.width * 0.76,
                height: main.height * 0.72
            )
        }()

        // 扣掉浏览器顶部标签栏/地址栏（或应用标题栏）及游戏门户侧边/底部广告安全边距。
        let isBrowser = bundleID.map(AXPageContentReader.isBrowserBundleID) ?? false
        let titleLower = (windowTitle ?? "").lowercased()
        let isGamePortal = ["poki", "crazygames", "4399", "7k7k", "y8", "miniclip"].contains { titleLower.contains($0) }
        let topInset = isBrowser ? min(135.0, bounds.height * 0.17) : min(44.0, bounds.height * 0.08)
        let leftInset = isGamePortal ? bounds.width * 0.14 : min(18.0, bounds.width * 0.03)
        let rightInset = isGamePortal ? bounds.width * 0.22 : min(18.0, bounds.width * 0.03)
        let bottomInset = isGamePortal ? bounds.height * 0.18 : min(20.0, bounds.height * 0.04)
        let roi = CGRect(
            x: bounds.origin.x + leftInset,
            y: bounds.origin.y + topInset,
            width: max(120, bounds.width - leftInset - rightInset),
            height: max(120, bounds.height - topInset - bottomInset)
        )
        return FrontWindowContext(pid: front.processIdentifier, bundleID: bundleID, windowTitle: windowTitle, canvasROI: roi)
    }

    @MainActor
    private static func axElementFrame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(), CFGetTypeID(sizeRef) == AXValueGetTypeID() else {
            return nil
        }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(unsafeDowncast(posRef, to: AXValue.self), .cgPoint, &origin),
              AXValueGetValue(unsafeDowncast(sizeRef, to: AXValue.self), .cgSize, &size),
              size.width > 0, size.height > 0 else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }

    /// 在浏览器窗口 AX 树中做轻量有界 BFS，精准查找嵌套游戏 iframe（嵌套 `AXWebArea`）的屏幕矩形，避免误划左右广告栏。
    @MainActor
    private static func findEmbeddedGameCanvasRect(in window: AXUIElement, windowRect: CGRect) -> CGRect? {
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var head = 0
        var visited = 0
        var webAreas: [CGRect] = []
        let windowArea = max(1.0, windowRect.width * windowRect.height)

        while head < queue.count, visited < 180 {
            let (node, depth) = queue[head]
            head += 1
            visited += 1

            var roleRef: CFTypeRef?
            let role = (AXUIElementCopyAttributeValue(node, kAXRoleAttribute as CFString, &roleRef) == .success ? roleRef as? String : nil) ?? ""
            if role == "AXWebArea", let rect = axElementFrame(node) {
                let area = rect.width * rect.height
                let ratio = area / windowArea
                if rect.width >= 380, rect.height >= 260, ratio >= 0.16, ratio <= 0.92 {
                    webAreas.append(rect)
                }
            }
            guard depth < 8 else { continue }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                for child in children.prefix(32) {
                    queue.append((child, depth + 1))
                }
            }
        }
        // 浏览器最外层页面本身也是一个大 AXWebArea；嵌套的游戏 iframe 通常是面积在 18%~78% 之间的子 AXWebArea。
        let nestedCandidates = webAreas.filter { ($0.width * $0.height) / windowArea <= 0.78 }
        return nestedCandidates.max { ($0.width * $0.height) < ($1.width * $1.height) }
    }

    // MARK: - 30fps ScreenCaptureKit ROI 原始帧流

    private struct RawBGRAFrame: Sendable {
        var bgra: [UInt8]
        var width: Int
        var height: Int
        var timestamp: Double
    }

    private final class StreamOutputDelegate: NSObject, SCStreamOutput, @unchecked Sendable {
        private let continuation: AsyncStream<RawBGRAFrame>.Continuation
        private let gridWidth: Int
        private let gridHeight: Int

        init(continuation: AsyncStream<RawBGRAFrame>.Continuation, gridWidth: Int, gridHeight: Int) {
            self.continuation = continuation
            self.gridWidth = gridWidth
            self.gridHeight = gridHeight
        }

        func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen,
                  sampleBuffer.isValid,
                  let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                return
            }
            CVPixelBufferLockBaseAddress(imageBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(imageBuffer, .readOnly) }

            let srcW = CVPixelBufferGetWidth(imageBuffer)
            let srcH = CVPixelBufferGetHeight(imageBuffer)
            let bytesPerRow = CVPixelBufferGetBytesPerRow(imageBuffer)
            guard srcW >= 16, srcH >= 16,
                  let base = CVPixelBufferGetBaseAddress(imageBuffer)?.assumingMemoryBound(to: UInt8.self) else {
                return
            }

            // 最近邻下采样到紧凑网格（如 160x100），单帧拷贝耗时 < 0.3ms。
            let dstW = gridWidth
            let dstH = gridHeight
            var out = [UInt8](repeating: 0, count: dstW * dstH * 4)
            for y in 0..<dstH {
                let sy = min(srcH - 1, (y * srcH) / dstH)
                let rowOffset = sy * bytesPerRow
                let dstRowOffset = y * dstW * 4
                for x in 0..<dstW {
                    let sx = min(srcW - 1, (x * srcW) / dstW)
                    let sIdx = rowOffset + sx * 4
                    let dIdx = dstRowOffset + x * 4
                    out[dIdx] = base[sIdx]
                    out[dIdx + 1] = base[sIdx + 1]
                    out[dIdx + 2] = base[sIdx + 2]
                    out[dIdx + 3] = 255
                }
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let timestamp = pts.isValid ? CMTimeGetSeconds(pts) : ProcessInfo.processInfo.systemUptime
            continuation.yield(RawBGRAFrame(bgra: out, width: dstW, height: dstH, timestamp: timestamp))
        }
    }

    private static func startLowLatencyCaptureStream(roi: CGRect) async throws -> (
        stream: AsyncStream<RawBGRAFrame>,
        stop: @Sendable () async -> Void
    ) {
        let content = try await SCShareableContent.current
        let mainID = CGMainDisplayID()
        let display = content.displays.first(where: {
            CGDisplayBounds($0.displayID).intersects(roi)
        }) ?? content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first

        guard let display else {
            throw CPMDiveError.unsupported("No capturable display found")
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = content.applications.filter { $0.processID == ownPID }
        let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])

        let displayBounds = CGDisplayBounds(display.displayID)
        // sourceRect 使用相对于该显示器左上角的点坐标。
        let localROI = CGRect(
            x: max(0, roi.origin.x - displayBounds.origin.x),
            y: max(0, roi.origin.y - displayBounds.origin.y),
            width: min(displayBounds.width, roi.size.width),
            height: min(displayBounds.height, roi.size.height)
        )

        let gridWidth = 160
        let aspect = max(0.35, min(1.5, localROI.height / max(1.0, localROI.width)))
        let gridHeight = max(64, min(140, Int((Double(gridWidth) * aspect).rounded())))

        let config = SCStreamConfiguration()
        config.sourceRect = localROI
        config.width = gridWidth * 2
        config.height = gridHeight * 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.capturesAudio = false
        config.queueDepth = 3

        let (asyncStream, continuation) = AsyncStream<RawBGRAFrame>.makeStream(bufferingPolicy: .bufferingNewest(2))
        let delegate = StreamOutputDelegate(continuation: continuation, gridWidth: gridWidth, gridHeight: gridHeight)
        let queue = DispatchQueue(label: "com.cpmdive.fruit-slicer.capture", qos: .userInteractive)
        let scStream = SCStream(filter: filter, configuration: config, delegate: nil)
        try scStream.addStreamOutput(delegate, type: .screen, sampleHandlerQueue: queue)
        try await scStream.startCapture()

        final class StreamHolder: @unchecked Sendable {
            private let lock = NSLock()
            private var stream: SCStream?
            private var delegate: StreamOutputDelegate?
            private var continuation: AsyncStream<RawBGRAFrame>.Continuation?

            init(stream: SCStream, delegate: StreamOutputDelegate, continuation: AsyncStream<RawBGRAFrame>.Continuation) {
                self.stream = stream
                self.delegate = delegate
                self.continuation = continuation
            }

            func stopOnce() async {
                let target: (SCStream?, AsyncStream<RawBGRAFrame>.Continuation?) = lock.withLock {
                    let s = stream
                    let c = continuation
                    stream = nil
                    delegate = nil
                    continuation = nil
                    return (s, c)
                }
                if let s = target.0 {
                    try? await s.stopCapture()
                }
                target.1?.finish()
            }
        }

        let holder = StreamHolder(stream: scStream, delegate: delegate, continuation: continuation)
        return (asyncStream, { await holder.stopOnce() })
    }
}
