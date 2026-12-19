import SwiftUI

/// 版本更新日志：按版本倒序展示每个阶段新增的主要功能与变化。
struct ChangeLogView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var settingsStore: SettingsStore

    private var accent: Color { Color(hex: settingsStore.settings.accentColorHex) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(ChangeLogData.releases) { release in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("v\(release.version)")
                                    .font(.headline)
                                    .foregroundStyle(accent)
                                Text(release.date)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if release.version == ChangeLogData.currentVersion {
                                    Text("当前版本")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(accent, in: Capsule())
                                }
                            }
                            Text(release.title)
                                .font(.subheadline.weight(.semibold))
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(release.changes, id: \.self) { change in
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(.green)
                                        Text(change)
                                            .font(.caption)
                                            .foregroundStyle(.primary)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 6)
                    }
                } header: {
                    Text("版本历史（共 \(ChangeLogData.releases.count) 个版本）")
                } footer: {
                    Text("Filee 全程本地离线处理，文件不会上传到任何地方。")
                }
            }
            .navigationTitle("更新日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
