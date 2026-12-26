import Foundation

enum PanelMetric: String, CaseIterable {
    case cpu, memory, network, disk

    var title: String {
        switch self {
        case .cpu: return "CPU"
        case .memory: return "内存"
        case .network: return "网速"
        case .disk: return "磁盘"
        }
    }

    var chartLabel: String {
        switch self {
        case .cpu: return "CPU 使用率"
        case .memory: return "内存使用率"
        case .network: return "网络上传和下载速度"
        case .disk: return "磁盘读取和写入速度"
        }
    }
}

// Panel order is independent of the optional metrics in the macOS status item.
struct CardLayout: Equatable {
    static let key = "panelMetricOrder"
    private(set) var items: [PanelMetric] = []

    init(_ saved: [String]? = nil) {
        for item in (saved ?? []).compactMap(PanelMetric.init(rawValue:)) + PanelMetric.allCases {
            if !items.contains(item) { items.append(item) }
        }
    }

    func destination(from index: Int, translation: CGFloat, stride: CGFloat) -> Int {
        guard stride > 0 else { return index }
        let position = CGFloat(index) + translation / stride
        return Int(min(max(position, 0), CGFloat(items.count - 1)).rounded())
    }

    mutating func move(_ item: PanelMetric, to index: Int) {
        guard let from = items.firstIndex(of: item), items.indices.contains(index), from != index else { return }
        items.remove(at: from)
        items.insert(item, at: index)
    }
}
