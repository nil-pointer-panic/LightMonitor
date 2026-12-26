import SwiftUI

struct ResiduePanel: View {
    @ObservedObject var state: PanelState
    let palette: PanelPalette
    @State private var confirmation: Set<Residue>?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Toggle("监听应用卸载", isOn: Binding(get: { state.watcherEnabled }, set: { state.changeWatcherEnabled?($0) }))
                .toggleStyle(.switch).font(.system(size: 12, weight: .medium))
            separator
            if let review = state.reviews.first {
                HStack {
                    Text(verbatim: review.app.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 6)
                    Text("已选 \(state.selection.count) / \(review.files.count) 项")
                        .font(.caption).monospacedDigit().foregroundStyle(palette.quiet).fixedSize()
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Residue.Match.allCases, id: \.self) { match in
                            let files = review.files.filter { $0.match == match }
                            if !files.isEmpty { section(match, files: files) }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .id(review.id)
                separator
                actions(review)
            } else {
                Text("暂无待确认的文件").font(.callout).foregroundStyle(palette.quiet)
                Spacer(minLength: 0)
            }
            if !state.result.isEmpty {
                ScrollView { Text(state.result).font(.caption).textSelection(.enabled) }
                    .frame(maxHeight: 48)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .disabled(state.cleaning)
        .onChange(of: state.selection) { confirmation = nil }
        .onDisappear { state.selection.removeAll() }
    }

    private var separator: some View {
        Rectangle().fill(palette.rule).frame(height: 1)
    }

    private func section(_ match: Residue.Match, files: [Residue]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                switch match {
                case .application: Label("主程序", systemImage: "app")
                case .component: Label("内置组件", systemImage: "puzzlepiece.extension")
                case .data: Label("应用数据", systemImage: "folder")
                case .name: Label("仅名称匹配", systemImage: "exclamationmark.triangle")
                }
                Text(verbatim: "\(files.count)").monospacedDigit()
                if match == .data {
                    Text("可能含个人文件，不参与全选").fontWeight(.regular).foregroundStyle(palette.quiet)
                } else if match == .name {
                    Text("请逐项核对，不参与全选").fontWeight(.regular).foregroundStyle(palette.quiet)
                }
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(match == .name || match == .data ? palette.amber : palette.cardAccent)
            ForEach(files) { file in
                let path = (file.url.path as NSString).abbreviatingWithTildeInPath
                Toggle(isOn: Binding(get: { state.selection.contains(file) }, set: {
                    if $0 { state.selection.insert(file) } else { state.selection.remove(file) }
                })) {
                    Text(verbatim: path).font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.checkbox)
                .disabled(confirmation != nil)
                .help(match == .name ? "文件名相同，归属未确认\n\(path)" : "应用标识 \(file.ownerID)\n\(path)")
            }
        }
    }

    @ViewBuilder private func actions(_ review: Review) -> some View {
        let bulk = review.bulkSelection
        if let confirmation {
            let count = confirmation.filter { $0.match == .name }.count
            let directories = confirmation.filter { $0.stamp.type == S_IFDIR }.count
            if directories > 0 {
                Text("将移走 \(directories) 个完整目录及其全部内容，请先核对其中的文件。")
                    .font(.caption).foregroundStyle(palette.amber).fixedSize(horizontal: false, vertical: true)
            }
            if count > 0 {
                Text("含 \(count) 项仅按名称匹配的文件，请确认它们属于此应用。")
                    .font(.caption).foregroundStyle(palette.amber).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                // Keep confirmation away from the original action to prevent double clicks.
                Button("确认移入 \(confirmation.count) 项", role: .destructive) {
                    self.confirmation = nil
                    guard state.reviews.first?.id == review.id, confirmation == state.selection,
                          confirmation.isSubset(of: review.files) else { return }
                    state.trash?()
                }.buttonStyle(.borderedProminent)
                Spacer()
                Button("取消") { self.confirmation = nil }.buttonStyle(.bordered)
            }
        } else {
            HStack(spacing: 8) {
                if !bulk.isEmpty {
                    Toggle("全选主程序和组件", isOn: Binding(get: { bulk.isSubset(of: state.selection) }, set: {
                        if $0 { state.selection.formUnion(bulk) } else { state.selection.subtract(bulk) }
                    })).toggleStyle(.checkbox).font(.caption)
                }
                Spacer(minLength: 0)
                Button("保留") { state.keepSelected() }
                    .buttonStyle(.bordered).disabled(state.selection.isEmpty)
                    .help("忽略所选项目，保留原文件")
                Button("移到废纸篓…") { confirmation = state.selection }
                    .buttonStyle(.borderedProminent).disabled(state.selection.isEmpty)
            }
        }
    }
}
