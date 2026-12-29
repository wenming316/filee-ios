import SwiftUI

/// Filee 标志性交互：把目标格式排成圆环，点选即应用（触摸版"甜甜圈"）
///
/// 自适应要点（v1.8.0）：
/// - 圆环直径不再硬编码，而是按可用宽度自适应并设上下限：小屏不溢出、大屏不过大。
/// - 切片、图标、字号、圆环线宽全部按直径比例计算，跟随 Dynamic Type 缩放。
/// - 中心标签用 .minimumScaleFactor 兜底，避免大字号/长标签溢出中心圆。
struct FormatDonutView: View {
    let formats: [ConversionFormat]
    @Binding var selected: ConversionFormat?
    let accent: Color
    let onSelect: (ConversionFormat) -> Void

    // 动态字体基准：用户放大字号时圆环同比放大。
    @ScaledMetric(relativeTo: .body) private var idealDiameter: CGFloat = 260

    var body: some View {
        GeometryReader { geo in
            // 取可用宽度与理想直径的较小值，并给出安全上下限。
            let diameter = min(max(min(geo.size.width, idealDiameter), 200), 340)
            ZStack {
                // 圆环底
                Circle()
                    .stroke(accent.opacity(0.15), lineWidth: diameter * 0.18)
                    .frame(width: diameter * 0.72, height: diameter * 0.72)

                // 中心显示当前选择
                VStack(spacing: 2) {
                    if let selected {
                        Text(selected.label)
                            .font(.system(size: diameter * 0.095, weight: .bold))
                            .minimumScaleFactor(0.6)
                            .lineLimit(1)
                            .foregroundStyle(accent)
                        Text(selected.kind.title)
                            .font(.system(size: diameter * 0.048))
                            .minimumScaleFactor(0.7)
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("选格式")
                            .font(.system(size: diameter * 0.06))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: diameter * 0.46, height: diameter * 0.46)

                // 圆环切片
                ForEach(Array(formats.enumerated()), id: \.element.id) { index, format in
                    donutSlice(format: format, index: index, count: formats.count, diameter: diameter)
                }
            }
            .frame(width: diameter, height: diameter)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // GeometryReader 需要一个明确高度，取理想直径 + 少量余量。
        .frame(height: min(max(idealDiameter, 200), 340) + 16)
    }

    private func donutSlice(format: ConversionFormat, index: Int, count: Int, diameter: CGFloat) -> some View {
        let angle = (Double(index) / Double(max(count, 1))) * 360.0
        let radius = diameter * 0.36
        let slice = diameter * 0.235
        let isSelected = selected?.id == format.id

        return Button {
            selected = format
            onSelect(format)
        } label: {
            VStack(spacing: 2) {
                Image(systemName: symbol(for: format))
                    .font(.system(size: slice * 0.30, weight: .semibold))
                Text(format.label)
                    .font(.system(size: slice * 0.19, weight: .bold))
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
            }
            .frame(width: slice, height: slice)
            .background(
                Circle()
                    .fill(isSelected ? accent : Color(.systemBackground))
                    .shadow(color: .black.opacity(0.08), radius: 4, y: 2)
            )
            .overlay(
                Circle().stroke(isSelected ? accent : accent.opacity(0.35), lineWidth: isSelected ? 3 : 1)
            )
            .foregroundStyle(isSelected ? .white : accent)
        }
        .buttonStyle(.plain)
        .position(
            x: diameter / 2 + CGFloat(cos(angle * .pi / 180)) * radius,
            y: diameter / 2 + CGFloat(sin(angle * .pi / 180)) * radius
        )
        .accessibilityLabel("转换为 \(format.label)")
    }

    private func symbol(for format: ConversionFormat) -> String {
        switch format.ext.lowercased() {
        case "jpg", "jpeg", "png", "heic", "tiff", "bmp": return "photo"
        case "mp4", "mov", "m4v": return "video"
        case "m4a", "caf", "wav", "mp3": return "waveform"
        case "pdf": return "doc.text"
        case "docx": return "doc"
        case "xlsx", "csv": return "tablecells"
        case "pptx": return "rectangle.on.rectangle"
        case "txt", "md": return "doc.plaintext"
        default: return "square.on.circle"
        }
    }
}
