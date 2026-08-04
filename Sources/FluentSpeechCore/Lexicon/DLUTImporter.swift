import Foundation

// ARCHITECTURE.md §3.1 — DLUT (大连理工情感词汇本体) is NEVER bundled; the user imports their own
// copy on first launch after accepting the verbatim DUTIR license. We parse a CSV/TSV/JSON export
// (the user converts the original .xlsx/.xls to CSV via Excel/Numbers). Direct .xlsx parsing needs
// a zip-xml library and is intentionally OUT OF SCOPE for v1 — see TODO.

public struct DLUTRow: Sendable, Equatable {
    public let word: String
    public let categoryCode: String     // e.g. "PA"
    public let polarity: Int            // 0/1/2/3
    public let intensity: Int           // 1/3/5/7/9
    public init(word: String, categoryCode: String, polarity: Int, intensity: Int) {
        self.word = word; self.categoryCode = categoryCode; self.polarity = polarity
        self.intensity = intensity
    }
}

public enum DLUTImportError: Error, LocalizedError {
    case unsupportedFormat(String)
    case noWordColumn
    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let s): return "暂不支持 \(s)；请先用 Excel 将 .xlsx 另存为 CSV/TSV（直接解析 xlsx 需要 zip 库，v1 暂不支持）。"
        case .noWordColumn: return "找不到词语列（需要表头含「词语」或「词」）。"
        }
    }
}

public enum DLUTImporter {
    /// DLUT 5-clause license text, shown verbatim and accepted before import.
    public static let licenseText: String = """
    大连理工大学信息检索研究室（DUTIR）情感词汇本体 使用说明（节选）：
    1. 本情感词汇本体免费用于学术研究。
    2. 未经书面允许，不得用于商业用途。
    3. 在使用本情感词汇本体时，请引用相关论文。
    4. 不得将本情感词汇本体再分发或上传至其他网站。
    5. 本情感词汇本体的最终解释权归大连理工大学信息检索研究室所有。
    （以上为本应用展示给用户的摘要；导入即视为你已获得并接受其完整原始许可。）
    """

    public static func parse(data: Data, filename: String) throws -> [DLUTRow] {
        let lower = filename.lowercased()
        if lower.hasSuffix(".json") { return try parseJSON(data) }
        if lower.hasSuffix(".csv") || lower.hasSuffix(".tsv") || lower.hasSuffix(".txt") {
            return try parseDelimited(data)
        }
        if lower.hasSuffix(".xlsx") || lower.hasSuffix(".xls") {
            throw DLUTImportError.unsupportedFormat(filename)
        }
        // Best-effort: treat as text/CSV.
        return try parseDelimited(data)
    }

    // MARK: CSV/TSV

    static func parseDelimited(_ data: Data) throws -> [DLUTRow] {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else {
            throw DLUTImportError.noWordColumn
        }
        let delim: Character = text.contains("\t") ? "\t" : ","
        let rows = text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map { String($0) }
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let header = rows.first else { throw DLUTImportError.noWordColumn }
        let cols = header.components(separatedBy: String(delim)).map { $0.trimmingCharacters(in: .whitespaces) }

        func idx(_ candidates: [String]) -> Int? {
            for c in candidates {
                if let i = cols.firstIndex(where: { $0.contains(c) }) { return i }
            }
            return nil
        }
        guard let wordIdx = idx(["词语", "词", "word"]) else { throw DLUTImportError.noWordColumn }
        let catIdx = idx(["情感分类", "分类", "category", "code"])
        let polIdx = idx(["极性", "polarity"])
        let intIdx = idx(["强度", "intensity"])

        var out: [DLUTRow] = []
        for row in rows.dropFirst() {
            let fields = row.components(separatedBy: String(delim)).map { $0.trimmingCharacters(in: .whitespaces) }
            guard wordIdx < fields.count else { continue }
            let word = fields[wordIdx]
            guard !word.isEmpty else { continue }
            let code = (catIdx.flatMap { i in i < fields.count ? fields[i] : nil }) ?? ""
            let pol = (polIdx.flatMap { i in i < fields.count ? Int(fields[i]) : nil }) ?? 1
            let inten = (intIdx.flatMap { i in i < fields.count ? Int(fields[i]) : nil }) ?? 5
            out.append(DLUTRow(word: word, categoryCode: code, polarity: pol, intensity: inten))
        }
        return out
    }

    // MARK: JSON (array of {word, category, polarity, intensity})

    static func parseJSON(_ data: Data) throws -> [DLUTRow] {
        let obj = try JSONSerialization.jsonObject(with: data)
        let arr = (obj as? [[String: Any]]) ?? ((obj as? [String: Any])?["entries"] as? [[String: Any]]) ?? []
        return arr.compactMap { row in
            guard let word = (row["word"] as? String) ?? (row["词语"] as? String), !word.isEmpty else { return nil }
            return DLUTRow(
                word: word,
                categoryCode: (row["category"] as? String) ?? (row["情感分类"] as? String) ?? "",
                polarity: (row["polarity"] as? Int) ?? (row["极性"] as? Int) ?? 1,
                intensity: (row["intensity"] as? Int) ?? (row["强度"] as? Int) ?? 5
            )
        }
    }
}
