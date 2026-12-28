import Foundation

/// 单元格边框线型（映射到 OOXML `ST_BorderStyle`），宽容解码常见 CSS/自然写法避免整表失败。
public enum SpreadsheetBorderStyle: String, Codable, Equatable, Hashable, Sendable {
    case none
    case thin
    case medium
    case thick
    case dashed
    case dotted
    case double

    public init(from decoder: any Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        switch raw {
        case "none", "no", "false", "0", "off": self = .none
        case "thin", "solid", "hair", "normal", "default", "light", "single", "1", "true", "yes": self = .thin
        case "medium", "bold", "semi", "2": self = .medium
        case "thick", "heavy", "strong", "3": self = .thick
        case "dashed", "dash": self = .dashed
        case "dotted", "dot": self = .dotted
        case "double": self = .double
        default: self = .thin
        }
    }
}

/// 单元格水平对齐方式（宽容解码 `middle`/`centre`/`start`/`end` 等常见别名）。
public enum SpreadsheetHorizontalAlign: String, Codable, Equatable, Hashable, Sendable {
    case left
    case center
    case right

    public init(from decoder: any Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        switch raw {
        case "center", "centre", "middle": self = .center
        case "right", "end": self = .right
        default: self = .left
        }
    }
}

/// 单元格垂直对齐方式（宽容解码 `middle`/`centre` 等常见别名）。
public enum SpreadsheetVerticalAlign: String, Codable, Equatable, Hashable, Sendable {
    case top
    case center
    case bottom

    public init(from decoder: any Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        switch raw {
        case "top": self = .top
        case "bottom": self = .bottom
        default: self = .center
        }
    }
}

/// 单元格值：支持文本、数值、布尔、空值，以及 `=` 开头的标准公式。
public enum SpreadsheetCellValue: Equatable, Hashable, Sendable, Codable {
    case empty
    case string(String)
    case number(Double)
    case bool(Bool)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .empty
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .number(Double(i))
        } else if let d = try? container.decode(Double.self) {
            self = d.isFinite ? .number(d) : .empty
        } else if let s = try? container.decode(String.self) {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            self = trimmed.isEmpty ? .empty : .string(s)
        } else {
            self = .empty
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .empty:
            try container.encodeNil()
        case let .string(text):
            try container.encode(text)
        case let .number(value):
            try container.encode(value)
        case let .bool(flag):
            try container.encode(flag)
        }
    }

    /// 若为 `=` 开头的公式，返回去掉前导 `=` 的表达式正文。
    public var formulaBody: String? {
        guard case let .string(text) = self else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("="), trimmed.count > 1 else { return nil }
        return String(trimmed.dropFirst())
    }

    /// 用于自动列宽估算的展示文本。
    public var displayWidthSample: String {
        switch self {
        case .empty:
            return ""
        case let .bool(flag):
            return flag ? "TRUE" : "FALSE"
        case let .number(value):
            if value.rounded() == value, abs(value) < 1e12 {
                return String(Int64(value))
            }
            return String(format: "%.2f", value)
        case let .string(text):
            if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("=") {
                return "123,456.00"
            }
            return text
        }
    }
}

/// 面向任意区域（如 `"A1:E1"` 或 `"C2:C10"`）的样式覆写规则。
public struct SpreadsheetStyleRule: Codable, Equatable, Hashable, Sendable {
    public var range: String
    public var fontName: String?
    public var fontSize: Double?
    public var bold: Bool?
    public var italic: Bool?
    public var fontColor: String?
    public var fillColor: String?
    public var horizontalAlign: SpreadsheetHorizontalAlign?
    public var verticalAlign: SpreadsheetVerticalAlign?
    public var wrapText: Bool?
    public var borderStyle: SpreadsheetBorderStyle?
    public var borderColor: String?
    public var outerBorderStyle: SpreadsheetBorderStyle?
    public var numberFormat: String?

    public init(
        range: String,
        fontName: String? = nil,
        fontSize: Double? = nil,
        bold: Bool? = nil,
        italic: Bool? = nil,
        fontColor: String? = nil,
        fillColor: String? = nil,
        horizontalAlign: SpreadsheetHorizontalAlign? = nil,
        verticalAlign: SpreadsheetVerticalAlign? = nil,
        wrapText: Bool? = nil,
        borderStyle: SpreadsheetBorderStyle? = nil,
        borderColor: String? = nil,
        outerBorderStyle: SpreadsheetBorderStyle? = nil,
        numberFormat: String? = nil
    ) {
        self.range = range
        self.fontName = fontName
        self.fontSize = fontSize
        self.bold = bold
        self.italic = italic
        self.fontColor = fontColor
        self.fillColor = fillColor
        self.horizontalAlign = horizontalAlign
        self.verticalAlign = verticalAlign
        self.wrapText = wrapText
        self.borderStyle = borderStyle
        self.borderColor = borderColor
        self.outerBorderStyle = outerBorderStyle
        self.numberFormat = numberFormat
    }

    private enum CodingKeys: String, CodingKey {
        case range, fontName, fontSize, bold, italic, fontColor, fillColor
        case horizontalAlign, verticalAlign, wrapText
        case borderStyle, borderColor, outerBorderStyle, numberFormat
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.range = (try? c.decode(String.self, forKey: .range)) ?? ""
        self.fontName = try? c.decodeIfPresent(String.self, forKey: .fontName)
        if let d = try? c.decodeIfPresent(Double.self, forKey: .fontSize) {
            self.fontSize = d
        } else if let s = try? c.decodeIfPresent(String.self, forKey: .fontSize), let d = Double(s) {
            self.fontSize = d
        } else {
            self.fontSize = nil
        }
        if let b = try? c.decodeIfPresent(Bool.self, forKey: .bold) {
            self.bold = b
        } else if let i = try? c.decodeIfPresent(Int.self, forKey: .bold) {
            self.bold = (i != 0)
        } else {
            self.bold = nil
        }
        self.italic = try? c.decodeIfPresent(Bool.self, forKey: .italic)
        self.fontColor = try? c.decodeIfPresent(String.self, forKey: .fontColor)
        self.fillColor = try? c.decodeIfPresent(String.self, forKey: .fillColor)
        self.horizontalAlign = try? c.decodeIfPresent(SpreadsheetHorizontalAlign.self, forKey: .horizontalAlign)
        self.verticalAlign = try? c.decodeIfPresent(SpreadsheetVerticalAlign.self, forKey: .verticalAlign)
        self.wrapText = try? c.decodeIfPresent(Bool.self, forKey: .wrapText)
        self.borderStyle = try? c.decodeIfPresent(SpreadsheetBorderStyle.self, forKey: .borderStyle)
        self.borderColor = try? c.decodeIfPresent(String.self, forKey: .borderColor)
        self.outerBorderStyle = try? c.decodeIfPresent(SpreadsheetBorderStyle.self, forKey: .outerBorderStyle)
        self.numberFormat = try? c.decodeIfPresent(String.self, forKey: .numberFormat)
    }
}

/// 单条元素解码失败时安全跳过，防止单条坏样式拖垮整张工作表。
private struct LossyDecodable<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: any Decoder) throws {
        self.value = try? T(from: decoder)
    }
}

/// 兼容字典 `{"1": 18, "A": 18}` 与数组 `[18, 12]` 两种列宽/行高表示。
private func decodeDimensionMap(from container: KeyedDecodingContainer<SpreadsheetSheetSpec.CodingKeys>, forKey key: SpreadsheetSheetSpec.CodingKeys) -> [String: Double] {
    if let dict = try? container.decodeIfPresent([String: Double].self, forKey: key) {
        return dict
    }
    if let strDict = try? container.decodeIfPresent([String: String].self, forKey: key) {
        var out: [String: Double] = [:]
        for (k, v) in strDict {
            if let d = Double(v) { out[k] = d }
        }
        return out
    }
    if let array = try? container.decodeIfPresent([Double].self, forKey: key) {
        var out: [String: Double] = [:]
        for (idx, val) in array.enumerated() {
            out["\(idx + 1)"] = val
        }
        return out
    }
    return [:]
}

/// 单张工作表的完整内容与样式规格。
public struct SpreadsheetSheetSpec: Codable, Equatable, Hashable, Sendable {
    public var name: String
    public var rows: [[SpreadsheetCellValue]]
    public var merges: [String]
    public var freezeHeader: Bool
    public var autoFilter: Bool
    public var headerRowIndex: Int?
    public var defaultGridBorder: SpreadsheetBorderStyle
    public var defaultBorderColor: String
    public var outerBorderStyle: SpreadsheetBorderStyle?
    public var columnWidths: [String: Double]
    public var rowHeights: [String: Double]
    public var styleRules: [SpreadsheetStyleRule]

    public init(
        name: String = "Sheet1",
        rows: [[SpreadsheetCellValue]] = [],
        merges: [String] = [],
        freezeHeader: Bool = true,
        autoFilter: Bool = false,
        headerRowIndex: Int? = 1,
        defaultGridBorder: SpreadsheetBorderStyle = .thin,
        defaultBorderColor: String = "#595959",
        outerBorderStyle: SpreadsheetBorderStyle? = nil,
        columnWidths: [String: Double] = [:],
        rowHeights: [String: Double] = [:],
        styleRules: [SpreadsheetStyleRule] = []
    ) {
        self.name = name
        self.rows = rows
        self.merges = merges
        self.freezeHeader = freezeHeader
        self.autoFilter = autoFilter
        self.headerRowIndex = headerRowIndex
        self.defaultGridBorder = defaultGridBorder
        self.defaultBorderColor = defaultBorderColor
        self.outerBorderStyle = outerBorderStyle
        self.columnWidths = columnWidths
        self.rowHeights = rowHeights
        self.styleRules = styleRules
    }

    fileprivate enum CodingKeys: String, CodingKey {
        case name, rows, merges, freezeHeader, autoFilter, headerRowIndex
        case defaultGridBorder, defaultBorderColor, outerBorderStyle
        case columnWidths, rowHeights, styleRules
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? "Sheet1"
        self.rows = (try? c.decodeIfPresent([[SpreadsheetCellValue]].self, forKey: .rows)) ?? []
        self.merges = ((try? c.decodeIfPresent([LossyDecodable<String>].self, forKey: .merges)) ?? []).compactMap(\.value)
        self.freezeHeader = (try? c.decodeIfPresent(Bool.self, forKey: .freezeHeader)) ?? true
        self.autoFilter = (try? c.decodeIfPresent(Bool.self, forKey: .autoFilter)) ?? false
        if let h = try? c.decodeIfPresent(Int.self, forKey: .headerRowIndex) {
            self.headerRowIndex = h
        } else {
            self.headerRowIndex = 1
        }
        self.defaultGridBorder = (try? c.decodeIfPresent(SpreadsheetBorderStyle.self, forKey: .defaultGridBorder)) ?? .thin
        self.defaultBorderColor = (try? c.decodeIfPresent(String.self, forKey: .defaultBorderColor)) ?? "#595959"
        self.outerBorderStyle = try? c.decodeIfPresent(SpreadsheetBorderStyle.self, forKey: .outerBorderStyle)
        self.columnWidths = decodeDimensionMap(from: c, forKey: .columnWidths)
        self.rowHeights = decodeDimensionMap(from: c, forKey: .rowHeights)
        self.styleRules = ((try? c.decodeIfPresent([LossyDecodable<SpreadsheetStyleRule>].self, forKey: .styleRules)) ?? [])
            .compactMap(\.value)
            .filter { !$0.range.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}

/// 整个 `.xlsx` 工作簿的结构化规格（支持多工作表与多轮口述增量修改）。
public struct SpreadsheetWorkbookSpec: Codable, Equatable, Hashable, Sendable {
    public var title: String
    public var summary: String
    public var sheets: [SpreadsheetSheetSpec]

    public init(title: String, summary: String = "", sheets: [SpreadsheetSheetSpec]) {
        self.title = title
        self.summary = summary
        self.sheets = sheets
    }

    private enum CodingKeys: String, CodingKey {
        case title, summary, sheets
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? "表格"
        self.summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        self.sheets = try c.decodeIfPresent([SpreadsheetSheetSpec].self, forKey: .sheets) ?? []
    }

    /// 清洗为安全的文件基名（禁止路径穿越与非法文件名字符）。
    public var safeFileBaseName: String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|\r\n\t")
        let cleaned = title
            .components(separatedBy: invalid)
            .joined(separator: " ")
            .replacingOccurrences(of: "..", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let collapsed = cleaned.split(whereSeparator: \.isWhitespace).joined(separator: "_")
        let final = collapsed.isEmpty ? "新建表格" : String(collapsed.prefix(48))
        return final
    }
}

/// 单元格矩形坐标范围（1-based 行列）。
public struct SpreadsheetCellRange: Equatable, Hashable, Sendable {
    public var startRow: Int
    public var startCol: Int
    public var endRow: Int
    public var endCol: Int

    public init(startRow: Int, startCol: Int, endRow: Int, endCol: Int) {
        self.startRow = min(startRow, endRow)
        self.endRow = max(startRow, endRow)
        self.startCol = min(startCol, endCol)
        self.endCol = max(startCol, endCol)
    }

    public func contains(row: Int, col: Int) -> Bool {
        row >= startRow && row <= endRow && col >= startCol && col <= endCol
    }

    /// 解析 A1 记法区域（如 `"A1:E10"` 或单格 `"B3"`）。
    public static func parse(_ raw: String) -> SpreadsheetCellRange? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ":")
        guard parts.count == 1 || parts.count == 2 else { return nil }
        guard let start = parseCellRef(String(parts[0])) else { return nil }
        let end = parts.count == 2 ? parseCellRef(String(parts[1])) : start
        guard let end else { return nil }
        return SpreadsheetCellRange(startRow: start.row, startCol: start.col, endRow: end.row, endCol: end.col)
    }

    public static func parseCellRef(_ raw: String) -> (row: Int, col: Int)? {
        let clean = raw.replacingOccurrences(of: "$", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        var colPart = ""
        var rowPart = ""
        for ch in clean {
            if ch.isASCII && ch.isLetter && rowPart.isEmpty {
                colPart.append(ch)
            } else if ch.isASCII && ch.isNumber {
                rowPart.append(ch)
            } else {
                return nil
            }
        }
        guard !colPart.isEmpty, let row = Int(rowPart), row >= 1 else { return nil }
        var col = 0
        for scalar in colPart.uppercased().unicodeScalars {
            let v = Int(scalar.value) - 64
            guard v >= 1 && v <= 26 else { return nil }
            col = col * 26 + v
        }
        guard col >= 1 else { return nil }
        return (row, col)
    }

    public static func columnLetters(for index: Int) -> String {
        var n = max(1, index)
        var chars: [Character] = []
        while n > 0 {
            let rem = (n - 1) % 26
            chars.append(Character(UnicodeScalar(65 + rem)!))
            n = (n - 1) / 26
        }
        return String(chars.reversed())
    }

    public static func cellRef(row: Int, col: Int) -> String {
        "\(columnLetters(for: col))\(row)"
    }
}

/// 零外部依赖的纯 Swift 标准 `.xlsx`（OOXML）生成器：
/// 直接输出符合 ECMA-376 的 ZIP 包，兼容 WPS Office、Microsoft Excel 与 Apple Numbers。
public enum XLSXWorkbookWriter: Sendable {
    public enum WriterError: Error, Equatable, Sendable {
        case emptyWorkbook
    }

    private struct FontKey: Hashable {
        var name: String
        var size: Double
        var bold: Bool
        var italic: Bool
        var colorARGB: String
    }

    private struct BorderEdge: Hashable {
        var style: SpreadsheetBorderStyle
        var colorARGB: String
    }

    private struct BorderKey: Hashable {
        var left: BorderEdge
        var right: BorderEdge
        var top: BorderEdge
        var bottom: BorderEdge

        static let none = BorderKey(
            left: BorderEdge(style: .none, colorARGB: "FF000000"),
            right: BorderEdge(style: .none, colorARGB: "FF000000"),
            top: BorderEdge(style: .none, colorARGB: "FF000000"),
            bottom: BorderEdge(style: .none, colorARGB: "FF000000")
        )
    }

    private struct CellStyleKey: Hashable {
        var font: FontKey
        var fillARGB: String?
        var border: BorderKey
        var hAlign: SpreadsheetHorizontalAlign?
        var vAlign: SpreadsheetVerticalAlign
        var wrapText: Bool
        var numberFormat: String?
    }

    private final class StyleRegistry {
        var customNumFmts: [(id: Int, code: String)] = []
        private var numFmtIndex: [String: Int] = [:]

        var fonts: [FontKey] = [
            FontKey(name: "PingFang SC", size: 11, bold: false, italic: false, colorARGB: "FF1F1F1F"),
        ]
        private var fontIndex: [FontKey: Int] = [:]

        // OOXML 要求 fillId=0 为 none，fillId=1 为 gray125。
        var solidFillARGBs: [String] = []
        private var fillIndex: [String: Int] = [:]

        var borders: [BorderKey] = [.none]
        private var borderIndex: [BorderKey: Int] = [.none: 0]

        var cellXfs: [(fontId: Int, fillId: Int, borderId: Int, numFmtId: Int, hAlign: SpreadsheetHorizontalAlign?, vAlign: SpreadsheetVerticalAlign, wrapText: Bool)] = [
            (0, 0, 0, 0, nil, .center, true),
        ]
        private var xfIndex: [CellStyleKey: Int] = [:]

        init() {
            fontIndex[fonts[0]] = 0
        }

        func register(_ key: CellStyleKey) -> Int {
            if let existing = xfIndex[key] { return existing }
            let fID = registerFont(key.font)
            let fillID = key.fillARGB.map(registerFill) ?? 0
            let bID = registerBorder(key.border)
            let numID = key.numberFormat.map(registerNumFmt) ?? 0
            let idx = cellXfs.count
            cellXfs.append((fID, fillID, bID, numID, key.hAlign, key.vAlign, key.wrapText))
            xfIndex[key] = idx
            return idx
        }

        private func registerFont(_ font: FontKey) -> Int {
            if let id = fontIndex[font] { return id }
            let id = fonts.count
            fonts.append(font)
            fontIndex[font] = id
            return id
        }

        private func registerFill(_ argb: String) -> Int {
            if let id = fillIndex[argb] { return id }
            let id = 2 + solidFillARGBs.count
            solidFillARGBs.append(argb)
            fillIndex[argb] = id
            return id
        }

        private func registerBorder(_ border: BorderKey) -> Int {
            if let id = borderIndex[border] { return id }
            let id = borders.count
            borders.append(border)
            borderIndex[border] = id
            return id
        }

        private func registerNumFmt(_ format: String) -> Int {
            let trimmed = format.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return 0 }
            if let id = numFmtIndex[trimmed] { return id }
            let id = 164 + customNumFmts.count
            customNumFmts.append((id, trimmed))
            numFmtIndex[trimmed] = id
            return id
        }

        func renderXML() -> String {
            var xml = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"# + "\n"
            xml += #"<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">"#
            if !customNumFmts.isEmpty {
                xml += "<numFmts count=\"\(customNumFmts.count)\">"
                for item in customNumFmts {
                    xml += "<numFmt numFmtId=\"\(item.id)\" formatCode=\"\(xmlEscape(item.code))\"/>"
                }
                xml += "</numFmts>"
            }
            xml += "<fonts count=\"\(fonts.count)\">"
            for font in fonts {
                xml += "<font>"
                if font.bold { xml += "<b/>" }
                if font.italic { xml += "<i/>" }
                xml += "<sz val=\"\(formatDecimal(font.size))\"/>"
                xml += "<color rgb=\"\(font.colorARGB)\"/>"
                xml += "<name val=\"\(xmlEscape(font.name))\"/>"
                xml += "</font>"
            }
            xml += "</fonts>"

            let fillCount = 2 + solidFillARGBs.count
            xml += "<fills count=\"\(fillCount)\">"
            xml += #"<fill><patternFill patternType="none"/></fill>"#
            xml += #"<fill><patternFill patternType="gray125"/></fill>"#
            for argb in solidFillARGBs {
                xml += #"<fill><patternFill patternType="solid"><fgColor rgb="\#(argb)"/><bgColor indexed="64"/></patternFill></fill>"#
            }
            xml += "</fills>"

            xml += "<borders count=\"\(borders.count)\">"
            for b in borders {
                xml += "<border>"
                xml += renderBorderSide("left", b.left)
                xml += renderBorderSide("right", b.right)
                xml += renderBorderSide("top", b.top)
                xml += renderBorderSide("bottom", b.bottom)
                xml += "<diagonal/>"
                xml += "</border>"
            }
            xml += "</borders>"

            xml += #"<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>"#
            xml += "<cellXfs count=\"\(cellXfs.count)\">"
            for xf in cellXfs {
                let applyFont = xf.fontId != 0 ? " applyFont=\"1\"" : ""
                let applyFill = xf.fillId != 0 ? " applyFill=\"1\"" : ""
                let applyBorder = xf.borderId != 0 ? " applyBorder=\"1\"" : ""
                let applyNum = xf.numFmtId != 0 ? " applyNumberFormat=\"1\"" : ""
                xml += "<xf numFmtId=\"\(xf.numFmtId)\" fontId=\"\(xf.fontId)\" fillId=\"\(xf.fillId)\" borderId=\"\(xf.borderId)\" xfId=\"0\"\(applyFont)\(applyFill)\(applyBorder)\(applyNum) applyAlignment=\"1\">"
                var align = "<alignment vertical=\"\(xf.vAlign.rawValue)\""
                if let h = xf.hAlign {
                    align += " horizontal=\"\(h.rawValue)\""
                }
                if xf.wrapText {
                    align += " wrapText=\"1\""
                }
                align += "/>"
                xml += align
                xml += "</xf>"
            }
            xml += "</cellXfs>"
            xml += #"<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>"#
            xml += "</styleSheet>"
            return xml
        }

        private func renderBorderSide(_ tag: String, _ edge: BorderEdge) -> String {
            guard edge.style != .none else { return "<\(tag)/>" }
            return "<\(tag) style=\"\(edge.style.rawValue)\"><color rgb=\"\(edge.colorARGB)\"/></\(tag)>"
        }
    }

    /// 将工作簿规格编码为完整的 `.xlsx` 二进制数据。
    public static func encode(_ spec: SpreadsheetWorkbookSpec) throws -> Data {
        guard !spec.sheets.isEmpty else {
            throw WriterError.emptyWorkbook
        }
        let styles = StyleRegistry()
        var sheetNames: [String] = []
        var usedLowerNames: Set<String> = []
        var sheetXMLs: [String] = []

        for (idx, sheet) in spec.sheets.enumerated() {
            let safeName = uniqueSheetName(sheet.name, index: idx + 1, used: &usedLowerNames)
            sheetNames.append(safeName)
            sheetXMLs.append(renderWorksheetXML(sheet, styles: styles))
        }

        var entries: [(path: String, data: Data)] = []
        entries.append(("[Content_Types].xml", Data(renderContentTypesXML(sheetCount: sheetNames.count).utf8)))
        entries.append(("_rels/.rels", Data(renderRootRelsXML().utf8)))
        entries.append(("xl/workbook.xml", Data(renderWorkbookXML(sheetNames: sheetNames).utf8)))
        entries.append(("xl/_rels/workbook.xml.rels", Data(renderWorkbookRelsXML(sheetCount: sheetNames.count).utf8)))
        entries.append(("xl/styles.xml", Data(styles.renderXML().utf8)))
        for (idx, xml) in sheetXMLs.enumerated() {
            entries.append(("xl/worksheets/sheet\(idx + 1).xml", Data(xml.utf8)))
        }
        return SimpleZipArchive.encode(entries: entries)
    }

    /// 将工作簿原子写入目标路径（先写同目录临时文件再原子替换，避免半写损坏）。
    public static func write(_ spec: SpreadsheetWorkbookSpec, to url: URL) throws {
        let data = try encode(spec)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        try data.write(to: tmp, options: .atomic)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
    }

    private static func renderWorksheetXML(_ sheet: SpreadsheetSheetSpec, styles: StyleRegistry) -> String {
        let parsedMerges = sheet.merges.compactMap(SpreadsheetCellRange.parse)
        let parsedRules: [(range: SpreadsheetCellRange, rule: SpreadsheetStyleRule)] = sheet.styleRules.compactMap { rule in
            guard let parsed = SpreadsheetCellRange.parse(rule.range) else { return nil }
            return (parsed, rule)
        }

        var maxRow = sheet.rows.count
        var maxCol = sheet.rows.map(\.count).max() ?? 0
        for merge in parsedMerges {
            maxRow = max(maxRow, merge.endRow)
            maxCol = max(maxCol, merge.endCol)
        }
        for pair in parsedRules {
            maxRow = max(maxRow, pair.range.endRow)
            maxCol = max(maxCol, pair.range.endCol)
        }
        maxRow = max(1, maxRow)
        maxCol = max(1, maxCol)

        let tableRange = SpreadsheetCellRange(startRow: 1, startCol: 1, endRow: maxRow, endCol: maxCol)
        let defaultBorderARGB = normalizeARGB(sheet.defaultBorderColor, fallback: "FF595959")
        let effectiveHeaderRow: Int? = {
            if let explicit = sheet.headerRowIndex, explicit >= 1, explicit <= maxRow {
                return explicit
            }
            return nil
        }()

        // 计算每列自适应宽度（中文按 2 宽估算，避免 WPS/Excel 显示 ###）。
        var computedWidths = Array(repeating: 10.0, count: maxCol)
        for r in 0..<sheet.rows.count {
            let rowIdx = r + 1
            let row = sheet.rows[r]
            for c in 0..<row.count {
                let colIdx = c + 1
                // 跨列合并的大标题格不拉宽第一列。
                let isHorizontalMerge = parsedMerges.contains {
                    $0.contains(row: rowIdx, col: colIdx) && $0.endCol > $0.startCol
                }
                if isHorizontalMerge { continue }
                let sample = row[c].displayWidthSample
                let width = estimateColumnWidth(sample)
                if width > computedWidths[c] {
                    computedWidths[c] = width
                }
            }
        }
        for (key, customWidth) in sheet.columnWidths {
            guard customWidth.isFinite, customWidth > 2 else { continue }
            if let colNum = Int(key), colNum >= 1, colNum <= maxCol {
                computedWidths[colNum - 1] = min(80, customWidth)
            } else if let ref = SpreadsheetCellRange.parseCellRef("\(key)1"), ref.col <= maxCol {
                computedWidths[ref.col - 1] = min(80, customWidth)
            }
        }

        var xml = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"# + "\n"
        xml += #"<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">"#
        xml += "<dimension ref=\"A1:\(SpreadsheetCellRange.cellRef(row: maxRow, col: maxCol))\"/>"

        // 视图与冻结表头。
        xml += "<sheetViews><sheetView workbookViewId=\"0\">"
        if sheet.freezeHeader, let headerRow = effectiveHeaderRow, headerRow < maxRow {
            let splitRow = headerRow
            let topLeft = "A\(splitRow + 1)"
            xml += "<pane ySplit=\"\(splitRow)\" topLeftCell=\"\(topLeft)\" activePane=\"bottomLeft\" state=\"frozen\"/>"
        }
        xml += "</sheetView></sheetViews>"
        xml += #"<sheetFormatPr defaultRowHeight="22"/>"#

        xml += "<cols>"
        for c in 0..<maxCol {
            let w = min(64, max(9, computedWidths[c]))
            xml += "<col min=\"\(c + 1)\" max=\"\(c + 1)\" width=\"\(formatDecimal(w))\" customWidth=\"1\"/>"
        }
        xml += "</cols>"

        xml += "<sheetData>"
        for rowIdx in 1...maxRow {
            let rowValues = rowIdx <= sheet.rows.count ? sheet.rows[rowIdx - 1] : []
            let explicitHeight = sheet.rowHeights["\(rowIdx)"]
            let isTitleRow = parsedMerges.contains { $0.startRow == rowIdx && $0.endRow == rowIdx && $0.endCol > $0.startCol }
            let rowHeight: Double
            if let explicitHeight, explicitHeight.isFinite, explicitHeight > 8 {
                rowHeight = min(180, explicitHeight)
            } else if isTitleRow {
                rowHeight = 30
            } else if rowIdx == effectiveHeaderRow {
                rowHeight = 26
            } else {
                rowHeight = 22
            }
            xml += "<row r=\"\(rowIdx)\" ht=\"\(formatDecimal(rowHeight))\" customHeight=\"1\">"

            for colIdx in 1...maxCol {
                let value = colIdx <= rowValues.count ? rowValues[colIdx - 1] : .empty
                let styleKey = resolveCellStyle(
                    row: rowIdx,
                    col: colIdx,
                    value: value,
                    sheet: sheet,
                    tableRange: tableRange,
                    headerRow: effectiveHeaderRow,
                    defaultBorderARGB: defaultBorderARGB,
                    rules: parsedRules
                )
                let styleID = styles.register(styleKey)
                let ref = SpreadsheetCellRange.cellRef(row: rowIdx, col: colIdx)

                if let formula = value.formulaBody {
                    xml += "<c r=\"\(ref)\" s=\"\(styleID)\"><f>\(xmlEscape(formula))</f></c>"
                } else {
                    switch value {
                    case .empty:
                        xml += "<c r=\"\(ref)\" s=\"\(styleID)\"/>"
                    case let .number(num):
                        xml += "<c r=\"\(ref)\" s=\"\(styleID)\"><v>\(formatNumericCell(num))</v></c>"
                    case let .bool(flag):
                        xml += "<c r=\"\(ref)\" s=\"\(styleID)\" t=\"b\"><v>\(flag ? "1" : "0")</v></c>"
                    case let .string(text):
                        xml += "<c r=\"\(ref)\" s=\"\(styleID)\" t=\"inlineStr\"><is><t xml:space=\"preserve\">\(xmlEscape(text))</t></is></c>"
                    }
                }
            }
            xml += "</row>"
        }
        xml += "</sheetData>"

        if sheet.autoFilter, let headerRow = effectiveHeaderRow, maxRow >= headerRow {
            xml += "<autoFilter ref=\"\(SpreadsheetCellRange.cellRef(row: headerRow, col: 1)):\(SpreadsheetCellRange.cellRef(row: maxRow, col: maxCol))\"/>"
        }

        if !parsedMerges.isEmpty {
            xml += "<mergeCells count=\"\(parsedMerges.count)\">"
            for merge in parsedMerges {
                let ref = "\(SpreadsheetCellRange.cellRef(row: merge.startRow, col: merge.startCol)):\(SpreadsheetCellRange.cellRef(row: merge.endRow, col: merge.endCol))"
                xml += "<mergeCell ref=\"\(ref)\"/>"
            }
            xml += "</mergeCells>"
        }

        xml += "</worksheet>"
        return xml
    }

    private static func resolveCellStyle(
        row: Int,
        col: Int,
        value: SpreadsheetCellValue,
        sheet: SpreadsheetSheetSpec,
        tableRange: SpreadsheetCellRange,
        headerRow: Int?,
        defaultBorderARGB: String,
        rules: [(range: SpreadsheetCellRange, rule: SpreadsheetStyleRule)]
    ) -> CellStyleKey {
        var font = FontKey(name: "PingFang SC", size: 11, bold: false, italic: false, colorARGB: "FF1F1F1F")
        var fillARGB: String? = nil
        var hAlign: SpreadsheetHorizontalAlign? = {
            if case .number = value { return .right }
            if value.formulaBody != nil { return .right }
            return nil
        }()
        var vAlign: SpreadsheetVerticalAlign = .center
        var wrapText = true
        var numberFormat: String? = nil

        // 表头行默认专业样式（可被 styleRules 任意覆写）。
        if let headerRow, row == headerRow {
            font.bold = true
            font.colorARGB = "FFFFFFFF"
            fillARGB = "FF1F4E78"
            hAlign = .center
        }

        let baseEdge = BorderEdge(style: sheet.defaultGridBorder, colorARGB: defaultBorderARGB)
        var border = BorderKey(left: baseEdge, right: baseEdge, top: baseEdge, bottom: baseEdge)
        if let outer = sheet.outerBorderStyle, outer != .none {
            let outerEdge = BorderEdge(style: outer, colorARGB: defaultBorderARGB)
            if row == tableRange.startRow { border.top = outerEdge }
            if row == tableRange.endRow { border.bottom = outerEdge }
            if col == tableRange.startCol { border.left = outerEdge }
            if col == tableRange.endCol { border.right = outerEdge }
        }

        for (range, rule) in rules where range.contains(row: row, col: col) {
            if let name = rule.fontName, !name.isEmpty { font.name = name }
            if let size = rule.fontSize, size.isFinite, size >= 6, size <= 72 { font.size = size }
            if let bold = rule.bold { font.bold = bold }
            if let italic = rule.italic { font.italic = italic }
            if let color = rule.fontColor { font.colorARGB = normalizeARGB(color, fallback: font.colorARGB) }
            if let fill = rule.fillColor {
                fillARGB = fill.lowercased() == "none" ? nil : normalizeARGB(fill, fallback: "FFFFFFFF")
            }
            if let align = rule.horizontalAlign { hAlign = align }
            if let va = rule.verticalAlign { vAlign = va }
            if let wrap = rule.wrapText { wrapText = wrap }
            if let fmt = rule.numberFormat { numberFormat = fmt }

            let ruleBorderARGB = rule.borderColor.map { normalizeARGB($0, fallback: defaultBorderARGB) } ?? defaultBorderARGB
            if let bStyle = rule.borderStyle {
                let edge = BorderEdge(style: bStyle, colorARGB: ruleBorderARGB)
                border = BorderKey(left: edge, right: edge, top: edge, bottom: edge)
            }
            if let outer = rule.outerBorderStyle, outer != .none {
                let edge = BorderEdge(style: outer, colorARGB: ruleBorderARGB)
                if row == range.startRow { border.top = edge }
                if row == range.endRow { border.bottom = edge }
                if col == range.startCol { border.left = edge }
                if col == range.endCol { border.right = edge }
            }
        }

        return CellStyleKey(
            font: font,
            fillARGB: fillARGB,
            border: border,
            hAlign: hAlign,
            vAlign: vAlign,
            wrapText: wrapText,
            numberFormat: numberFormat
        )
    }

    private static func renderContentTypesXML(sheetCount: Int) -> String {
        var xml = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"# + "\n"
        xml += #"<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">"#
        xml += #"<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>"#
        xml += #"<Default Extension="xml" ContentType="application/xml"/>"#
        xml += #"<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>"#
        xml += #"<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>"#
        for i in 1...sheetCount {
            xml += "<Override PartName=\"/xl/worksheets/sheet\(i).xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/>"
        }
        xml += "</Types>"
        return xml
    }

    private static func renderRootRelsXML() -> String {
        #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"# + "\n"
            + #"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">"#
            + #"<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>"#
            + "</Relationships>"
    }

    private static func renderWorkbookXML(sheetNames: [String]) -> String {
        var xml = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"# + "\n"
        xml += #"<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets>"#
        for (idx, name) in sheetNames.enumerated() {
            xml += "<sheet name=\"\(xmlEscape(name))\" sheetId=\"\(idx + 1)\" r:id=\"rId\(idx + 1)\"/>"
        }
        xml += "</sheets></workbook>"
        return xml
    }

    private static func renderWorkbookRelsXML(sheetCount: Int) -> String {
        var xml = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"# + "\n"
        xml += #"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">"#
        for i in 1...sheetCount {
            xml += "<Relationship Id=\"rId\(i)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet\(i).xml\"/>"
        }
        xml += "<Relationship Id=\"rId\(sheetCount + 1)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles\" Target=\"styles.xml\"/>"
        xml += "</Relationships>"
        return xml
    }

    private static func uniqueSheetName(_ raw: String, index: Int, used: inout Set<String>) -> String {
        let forbidden = CharacterSet(charactersIn: ":\\/?*[]")
        var base = raw.components(separatedBy: forbidden).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { base = "Sheet\(index)" }
        base = String(base.prefix(31))
        var candidate = base
        var suffix = 2
        while used.contains(candidate.lowercased()) {
            let tail = "_\(suffix)"
            candidate = String(base.prefix(max(1, 31 - tail.count))) + tail
            suffix += 1
        }
        used.insert(candidate.lowercased())
        return candidate
    }

    private static func estimateColumnWidth(_ text: String) -> Double {
        let longestLine = text.split(separator: "\n", omittingEmptySubsequences: false).max(by: { $0.count < $1.count }) ?? ""
        var units = 0.0
        for scalar in longestLine.unicodeScalars {
            // 中日韩及全角符号按 2.0 字符宽计算。
            if scalar.value >= 0x2E80 {
                units += 2.1
            } else {
                units += 1.05
            }
        }
        return min(52, max(10, ceil(units) + 4))
    }

    private static func normalizeARGB(_ raw: String, fallback: String) -> String {
        let hex = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
            .uppercased()
        let isHex = hex.unicodeScalars.allSatisfy {
            ($0.value >= 48 && $0.value <= 57) || ($0.value >= 65 && $0.value <= 70)
        }
        guard isHex else { return fallback }
        if hex.count == 6 { return "FF" + hex }
        if hex.count == 8 { return hex }
        return fallback
    }

    private static func xmlEscape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count + 8)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            default:
                // 过滤 XML 1.0 非法控制字符，保留 Tab/LF/CR。
                let v = scalar.value
                if v == 0x09 || v == 0x0A || v == 0x0D || v >= 0x20 {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }

    private static func formatDecimal(_ value: Double) -> String {
        if value.rounded() == value {
            return String(Int(value))
        }
        return String(format: "%.2f", value)
    }

    private static func formatNumericCell(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        if value.rounded() == value, abs(value) < 1e15 {
            return String(Int64(value))
        }
        return String(value)
    }
}

/// 零外部依赖的纯 Swift 标准 ZIP 打包器（STORED method=0 + IEEE CRC-32）。
private enum SimpleZipArchive {
    private static let crcTable: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }

    static func encode(entries: [(path: String, data: Data)]) -> Data {
        var archive = Data()
        var centralDirectory = Data()

        for entry in entries {
            let nameData = Data(entry.path.utf8)
            let crc = crc32(entry.data)
            let size = UInt32(entry.data.count)
            let localOffset = UInt32(archive.count)

            // Local file header (PK\x03\x04)
            appendUInt32(&archive, 0x04034B50)
            appendUInt16(&archive, 20)           // version needed to extract
            appendUInt16(&archive, 0x0800)       // UTF-8 filename flag
            appendUInt16(&archive, 0)            // compression method: stored
            appendUInt16(&archive, 0)            // mod time
            appendUInt16(&archive, 0x5421)       // mod date
            appendUInt32(&archive, crc)
            appendUInt32(&archive, size)
            appendUInt32(&archive, size)
            appendUInt16(&archive, UInt16(nameData.count))
            appendUInt16(&archive, 0)            // extra length
            archive.append(nameData)
            archive.append(entry.data)

            // Central directory header (PK\x01\x02)
            appendUInt32(&centralDirectory, 0x02014B50)
            appendUInt16(&centralDirectory, 20)
            appendUInt16(&centralDirectory, 20)
            appendUInt16(&centralDirectory, 0x0800)
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0x5421)
            appendUInt32(&centralDirectory, crc)
            appendUInt32(&centralDirectory, size)
            appendUInt32(&centralDirectory, size)
            appendUInt16(&centralDirectory, UInt16(nameData.count))
            appendUInt16(&centralDirectory, 0)   // extra length
            appendUInt16(&centralDirectory, 0)   // comment length
            appendUInt16(&centralDirectory, 0)   // disk number
            appendUInt16(&centralDirectory, 0)   // internal attrs
            appendUInt32(&centralDirectory, 0)   // external attrs
            appendUInt32(&centralDirectory, localOffset)
            centralDirectory.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDirectory.count)
        archive.append(centralDirectory)

        // End of central directory record (PK\x05\x06)
        appendUInt32(&archive, 0x06054B50)
        appendUInt16(&archive, 0)
        appendUInt16(&archive, 0)
        appendUInt16(&archive, UInt16(entries.count))
        appendUInt16(&archive, UInt16(entries.count))
        appendUInt32(&archive, cdSize)
        appendUInt32(&archive, cdOffset)
        appendUInt16(&archive, 0)
        return archive
    }

    private static func appendUInt16(_ data: inout Data, _ value: UInt16) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}
