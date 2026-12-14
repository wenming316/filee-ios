import Foundation

/// 单个转换任务的状态
enum JobStatus: Equatable {
    case waiting
    case converting
    case done
    case failed(String)

    var isFinished: Bool {
        switch self {
        case .done, .failed: return true
        default: return false
        }
    }
}

/// 一条转换任务：一个输入文件 -> 一个目标格式 -> 若干输出文件
struct ConversionJob: Identifiable, Equatable {
    let id: UUID
    let sourceURL: URL
    let sourceName: String
    let kind: MediaKind
    let target: ConversionFormat
    var status: JobStatus
    var outputURLs: [URL]
    var progress: Double

    init(
        id: UUID = UUID(),
        sourceURL: URL,
        target: ConversionFormat,
        kind: MediaKind,
        status: JobStatus = .waiting,
        outputURLs: [URL] = [],
        progress: Double = 0
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.sourceName = sourceURL.lastPathComponent
        self.kind = kind
        self.target = target
        self.status = status
        self.outputURLs = outputURLs
        self.progress = progress
    }

    static func == (lhs: ConversionJob, rhs: ConversionJob) -> Bool {
        lhs.id == rhs.id && lhs.status == rhs.status && lhs.progress == rhs.progress
    }
}
