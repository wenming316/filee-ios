import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var store: SettingsStore
    @Environment(\.dismiss) private var dismiss

    /// 为 AppSettings 的任意字段创建可写绑定（settings 是计算属性，不能用 $ 投影）
    private func bind<T>(_ keyPath: WritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(
            get: { store.settings[keyPath: keyPath] },
            set: { store.settings[keyPath: keyPath] = $0 }
        )
    }

    private var s: AppSettings { store.settings }

    var body: some View {
        NavigationStack {
            Form {
                Section("图片") {
                    Stepper(value: bind(\.imageQuality).animation(), in: 0.3...1.0, step: 0.05) {
                        Label("JPG 质量", systemImage: "photo")
                        Spacer()
                        Text("\(Int(s.imageQuality * 100))%").foregroundStyle(.secondary)
                    }
                    Stepper(value: bind(\.maxImageDimension), in: 0...4096, step: 100) {
                        Label("最大边", systemImage: "arrow.up.left.and.arrow.down.right")
                        Spacer()
                        Text(s.maxImageDimension == 0 ? "原始" : "\(s.maxImageDimension) px")
                            .foregroundStyle(.secondary)
                    }
                    Toggle("转为灰度", isOn: bind(\.convertGrayscale))
                }

                Section("PDF") {
                    Stepper(value: bind(\.pdfRenderScale), in: 1.0...4.0, step: 0.1) {
                        Label("渲染清晰度", systemImage: "doc.text")
                        Spacer()
                        Text(String(format: "%.1fx", s.pdfRenderScale)).foregroundStyle(.secondary)
                    }
                }

                Section("视频") {
                    Picker("导出质量", selection: bind(\.videoQuality)) {
                        ForEach(AppSettings.VideoQuality.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("尺寸", selection: bind(\.videoResize)) {
                        ForEach(AppSettings.VideoResize.allCases) { Text($0.title).tag($0) }
                    }
                }

                Section("微信语音（.aud → MP3）") {
                    Picker("解码采样率", selection: bind(\.audSampleRate)) {
                        Text("24000 Hz（推荐）").tag(24000)
                        Text("16000 Hz").tag(16000)
                        Text("8000 Hz").tag(8000)
                    }
                    Text("声音变快或变慢时，切换采样率后重新转换。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("输出") {
                    Toggle("保留原文件名", isOn: bind(\.keepOriginalName))
                    Toggle("图片同时存入相册", isOn: bind(\.saveToPhotoLibrary))
                }

                Section("外观") {
                    Picker("主题", selection: bind(\.appearance)) {
                        ForEach(AppSettings.Appearance.allCases) { Text($0.title).tag($0) }
                    }
                    ColorPicker("主题色", selection: Binding(
                        get: { Color(hex: store.settings.accentColorHex) },
                        set: { store.settings.accentColorHex = $0.toHex() }
                    ))
                }

                Section {
                    Button("恢复默认设置", role: .destructive) { store.reset() }
                }

                Section {
                    NavigationLink {
                        ChangeLogView().environmentObject(store)
                    } label: {
                        HStack {
                            Label("版本与更新日志", systemImage: "info.circle")
                            Spacer()
                            Text("v\(ChangeLogData.currentVersion) (\(ChangeLogData.currentBuild))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section {
                    Text("Filee for iOS · 本地离线转换，文件不会上传。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

extension Color {
    func toHex() -> String {
        guard let components = UIColor(self).cgColor.components, components.count >= 3 else {
            return "7F77DD"
        }
        let r = Int(components[0] * 255)
        let g = Int(components[1] * 255)
        let b = Int(components[2] * 255)
        return String(format: "%02X%02X%02X", r, g, b)
    }
}
