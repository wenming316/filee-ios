import Foundation

/// Filee 版本更新日志数据（内置于 App，离线可查）。
/// 每个 Release 记录一个功能阶段的主要新增与变化，按版本倒序展示。
enum ChangeLogData {

    struct Release: Identifiable {
        let version: String
        let date: String
        let title: String
        let changes: [String]
        var id: String { version }
    }

    /// 全部版本记录（新 → 旧）
    static let releases: [Release] = [
        Release(version: "1.9.11", date: "2026-12-31", title: "修复 Base64 异常 + 新增扫描全能王链接转 PDF", changes: [
            "修复真机转码报 Base64 InvalidCharacterError 的问题：引擎内所有 Base64 编解码改为纯 JavaScript 字节实现，不再调用 WebKit 内置 atob/btoa，彻底规避部分 iOS WebKit 对大字符串/特殊字符抛 InvalidCharacterError",
            "WASM 二进制与文件数据的 Base64 解码同样改为纯字节实现，编解码链路全离线、全兼容",
            "macOS WebKit 回归脚本新增禁用 atob/btoa 验证：运行前将两者覆盖为抛异常，连续 10 轮转码仍全部通过",
            "新增功能：粘贴扫描全能王（CamScanner）分享链接，自动解析全部扫描页原图并合成 PDF，本地离线完成"
        ]),
        Release(version: "1.9.10", date: "2026-12-31", title: "彻底修复转换时 App 闪退", changes: [
            "修复备用通信通道把顶层字符串/数字传给 JSONSerialization 时使用 try! 导致 App 直接闪退的问题，并允许顶层标量编码、改为可恢复错误处理",
            "引擎已返回明确转码错误时立即上报，不再无意义地启动备用通道重复解码，避免内存峰值翻倍",
            "修复 OPUS 解码器销毁时重复释放指针造成的 WASM 堆损坏，并补充分层回归与循环转码验证",
            "OPUS 语音不再按采样率重复尝试（采样率由文件头决定）；主通道超时后也不会再并行启动第二份任务"
        ]),
        Release(version: "1.9.9", date: "2026-12-30", title: "彻底修复 OPUS 语音真机转码异常", changes: [
            "微信 OPUS 语音改用纯 Base64 的 libopus WASM 直接解码，不再使用含特殊控制字符的第三方内嵌脚本，消除 WebKit 解析差异导致的真机异常",
            "修复备用通道参数误传为数组的问题，此前会永远轮询不到任务并虚报「30 秒无响应」",
            "新增安全结果通道，JS 异常会把真实原因、帧号、采样率、声道与文件头信息直接显示出来，不再只显示泛化的 A JavaScript exception occurred",
            "兼容保留字节非 0 的 OPUS 容器变体，并完整回归 8000~48000Hz 单声道/双声道与 SILK 旧样本"
        ]),
        Release(version: "1.9.8", date: "2026-12-30", title: "新增微信 OPUS 语音转 MP3", changes: [
            "微信语音出现第二种封装 #!OPUS_RAW_V1（文件头不是 SILK_V3），此前会提示「无法识别 SILK v3 语音帧」",
            "内置 libopus WASM 解码器（wasm-audio-decoders/opus-decoder），采样率与声道数从文件头自动读取，无需手动设置采样率",
            "支持 8000 / 12000 / 16000 / 24000 / 48000 Hz 单双声道，按 2 字节小端帧长切分并处理丢包隐藏帧",
            "OPUS 语音整文件一次解码转码，仍走与 SILK 相同的双通道通信与 30 秒超时保护，全程本地离线"
        ]),
        Release(version: "1.9.7", date: "2026-12-30", title: "重做 JS 通信通道，彻底解决转换卡 0%", changes: [
            "弃用不可靠的 WKScriptMessageHandler 回调通道：真机上 postMessage 结果始终收不到，导致一直停在「转换中 0%」",
            "改用系统原生 callAsyncJavaScript（WebKit 内部 await JS Promise）作为主通道，失败时自动降级为 evaluateJavaScript 启动任务 + 轮询结果的双通道机制",
            "所有通道均设 30 秒硬超时，无论成功失败最迟 30 秒给出明确结论，不会再无限等待",
            "格式不支持、引擎无响应等确定性错误不再重复切换采样率重试，最多重试 1 次并直接显示原因",
            "队列行新增阶段提示「准备转换引擎…」，转换过程中不再只有 0% 让人误判卡死"
        ]),
        Release(version: "1.9.6", date: "2026-12-30", title: "彻底修复 silk.wasm URL 解析失败导致的转码失败", changes: [
            "定位从首个版本至今的真正根因：Emscripten 在使用内联 WASM 前会先执行 new URL(\"silk.wasm\", location.href)，而 loadHTMLString(baseURL: nil) 下 location.href 为 about:blank，URL 解析直接抛异常",
            "为 silk-wasm 配置 locateFile 返回合法的 https://localhost/silk.wasm 并移除 new URL(location.href) 调用；WASM 二进制仍全部内联使用，全程零网络请求",
            "加载引擎时指定合法 baseURL（https://localhost/），避免 about:blank 下任何相对 URL 解析异常"
        ]),
        Release(version: "1.9.5", date: "2026-12-30", title: "修复 .aud 转换卡在 0% 不结束的问题", changes: [
            "定位根因：离屏 WKWebView 未加入视图层级时 iOS 会暂停其页面进程，WASM 编译与消息回调全部冻结，导致一直显示「转换中 0%」",
            "修复：引擎 WebView 现挂载到 keyWindow（1×1、透明、不可交互），页面进程保持活跃，解码与回传正常执行",
            "修复：ENGINE_READY 原在脚本加载后同步置位造成「假就绪」，现改为 WASM 编译完成后才就绪，编译失败会直接报出原因",
            "单批解码超时由 90 秒缩短为 45 秒，引擎无响应时更快给出明确提示"
        ]),
        Release(version: "1.9.4", date: "2026-12-30", title: "兼容无文件头微信 .aud 裸 SILK 帧流", changes: [
            "修复批量导出的微信语音（如 000002_语音_6640秒.aud）缺少 #!SILK_V3 文件头时提示「不是 SILK v3 语音」的问题，现按 2 字节小端帧长自动识别裸 SILK v3 帧流与 0~4 字节前缀变体",
            "识别 AMR-NB（#!AMR）及常见音频容器并给出明确编码提示，不再误判；无法识别时输出文件头十六进制诊断信息",
            "格式不支持时直接报错，不再在 4 个采样率之间重复重试"
        ]),
        Release(version: "1.9.3", date: "2026-12-30", title: "长语音 .aud 改为流式分批转换", changes: [
            "按 SILK v3 帧边界将长语音切成约 10 秒一批，逐批解码并即时编码回传，内存占用恒定，解决数十分钟微信语音一直卡在「转换中」的问题",
            "批次之间重叠 8 帧平滑解码器状态，避免分段边界音质跳变；转换过程实时显示百分比进度",
            "修复队列行在转换期间仍显示「待转换」的问题，现在会显示「转换中 xx%」",
            "每批独立超时保护（90 秒），引擎异常时及时报错而不是无限等待"
        ]),
        Release(version: "1.9.2", date: "2026-12-29", title: "修复 .aud 微信头与 MP3 编码兼容性", changes: [
            "修复微信 .aud 文件头在 #!SILK_V3 后多出 0x02 导致的 SILK 解码失败，改为多候选头自动规范化",
            "修复 lamejs 输出 Int8Array 负字节直接转 base64 触发的 Invalid character 错误，MP3 编码结果可正常输出",
            "保留分块回传与 PCM 复制，长语音转换稳定性和内存表现同步保持"
        ]),
        Release(version: "1.9.1", date: "2026-12-29", title: "修复 .aud 转 MP3 引擎回调报错", changes: [
            "修复 WKWebView 直接调用 async 引擎函数返回 Promise 导致的「JavaScript execution returned a result of an unsupported type」错误，改为原生消息桥异步回调",
            "MP3 编码结果改为分块回传，并去除解码 PCM 的冗余内存拷贝，显著降低长语音（如数小时微信录音）转换时的内存峰值",
            "队列失败原因最多显示两行，便于查看完整错误提示"
        ]),
        Release(version: "1.9.0", date: "2026-12-29", title: "新增微信 .aud 语音转 MP3", changes: [
            "内置 AudToMp3Engine 离线转码引擎（SILK v3 解码 WASM + LAME MP3 编码），微信 .aud 语音可直接转 MP3，全程本地处理、不联网不上传",
            "支持从文件 App、其他 App「用 Filee 打开」及「检查外部文件」导入 .aud，注册专有 UTI，并在系统打开方式中可选 Filee",
            "设置中可切换 24000 / 16000 / 8000 Hz 解码采样率，声音变调时一键重转；默认采样率失败会自动尝试其他常用采样率"
        ]),
        Release(version: "1.8.9", date: "2026-12-27", title: "新增 PPTX 转 PDF 保真直转", changes: [
            "PPTX 转 PDF 改为原生 PresentationML 直转，按幻灯片绝对坐标还原形状、组合、渐变、表格与图片",
            "支持 SmartArt（读取 PowerPoint 预生成的 diagrams/drawing 矢量形状树）与主题配色继承",
            "保留母版/版式公共元素、富文本字体字号颜色对齐与文本框内边距，异常时回退旧链路"
        ]),
        Release(version: "1.8.8", date: "2026-12-27", title: "修复表格卡片叠页与文字重叠", changes: [
            "修正表格绘制起点：每个表格从当前排版纵坐标续排，不再每次从页顶开始，彻底解决单格表格卡片互相覆盖、文字重叠的问题",
            "补齐单元格内行距（line/lineRule）计算，表格行高与原文一致，页面数与 LibreOffice 基准接近",
            "目录页码随正文真实分页重算，TOC 书签与内部跳转保持正确"
        ]),
        Release(version: "1.8.7", date: "2026-12-27", title: "重构 DOCX 表格保真渲染", changes: [
            "按 tblGrid 网格列宽精确还原表格，修复此前所有列等宽导致窄列文字竖排与页面裁切的问题",
            "完整支持 gridSpan 横向合并、vMerge 纵向合并、gridBefore/gridAfter 行偏移、单元格边距与垂直对齐",
            "支持 tblBorders/tcBorders 六向边框与 tblStyle 边框继承，无边框表格不再误画框线",
            "单元格内按原段落与文字样式（字体/字号/粗斜体/颜色/对齐/行距）排版，超长表格按行切片跨页续排，内容不再丢失"
        ]),
        Release(version: "1.8.6", date: "2026-12-27", title: "修复 DOCX 转 PDF 仅输出空白页", changes: [
            "修复 OOXML 轻量 XML 树构建器根节点未入栈的问题：此前 parseXML 恒返回空节点，导致所有 DOCX 解析不出正文而只输出 1 页空白 PDF",
            "parseXML 现返回真实 XML 根元素（w:document / w:styles / Relationships / w:hdr 等），rels、样式表、页面设置、正文块与页眉页脚均可正确读取",
            "直转解析结果为空时主动抛错并回退旧链路，杜绝再次生成空白 PDF"
        ]),
        Release(version: "1.8.5", date: "2026-12-27", title: "DOCX 转 PDF 升级为保真直转引擎", changes: [
            "结合可执行脚本 tools/docx_to_pdf_direct.py 的 LibreOffice Writer 直转策略，新增原生 DOCX 保真直转引擎，不经 HTML 重排，直接解析 OOXML 二进制",
            "完整保留 sectPr 纸张与页边距、styles.xml 样式继承、字体/字号/粗斜体/颜色、对齐/缩进/行距、表格、页眉页脚与绝对定位锚点图片（修复逐页图片版 DOCX 被缩放、错位）",
            "两遍排版重算 TOC / PAGEREF 域页码，修复目录页码占位全为 1 的问题；输出 PDF 书签大纲与目录内部跳转/外部超链接",
            "直转异常时自动回退既有富文本渲染链路，保证转换稳定"
        ]),
        Release(version: "1.8.4", date: "2026-12-24", title: "微信文章智能分流：自动区分图文与纯图片教程", changes: [
            "新增 WeChatArticleAnalyzer：抓取一次 HTML 后按正文文字量、#js_content 容器、mmbiz 图片数与 img 标签数综合评分，自动选择「图文排版」或「多图逐页」",
            "从微信分享 / 打开方式进入的公众号链接同样走智能分流，不再一律走正文排版，避免纯图片教程被缩放或抓不到正文",
            "自动模式下首选链路失败会用同一份 HTML 自动回退另一条链路，并在提示中明示实际采用的模式与判定理由",
            "「微信文章转 PDF」= 智能判别，「微信多图转 PDF」= 强制原图逐页；显式选择始终优先，可随时一键换模式重试"
        ]),
        Release(version: "1.8.3", date: "2026-12-24", title: "新增微信公众号多图转 PDF", changes: [
            "新增「微信多图转 PDF」入口：粘贴公众号文章链接，自动提取正文全部图片并逐页合成单个 PDF，适合纯图片教程与长截图",
            "提取逻辑从整篇 HTML 抓取 mmbiz 图片地址，不依赖 div#js_content 与 img 标签，兼容 JS 动态渲染型文章",
            "内置自动筛图：64×64 灰度缩略图 MSE 去重 + 600px 小图过滤，自动剔除重复封面与推广小图",
            "与 weixin-article-pdf 技能全自动模式算法对齐；原有「微信文章转 PDF」正文排版模式保持不变"
        ]),
        Release(version: "1.8.2", date: "2026-12-22", title: "Markdown 转 PDF 升级为精排版渲染", changes: [
            "MD / Markdown 转 PDF 新增原生 Markdown 解析器，完整渲染标题、粗斜体、删除线、行内代码、代码块、引用、列表、任务列表、表格、链接与图片",
            "改用浏览器内核 + 精排版样式输出 PDF：中文字体优化、表格斑马纹与对齐、代码块语言标签、引用块样式，排版与专业 md 转 PDF 工具一致",
            "修复旧版 MD 转 PDF 只输出纯文本、丢失全部 Markdown 语法与版式的问题",
            "内置 HTML 转义与链接协议白名单，防止文档中的脚本注入"
        ]),
        Release(version: "1.8.1", date: "2026-12-22", title: "HTML 转 PDF 升级为浏览器内核渲染", changes: [
            "HTML / 微信公众号文章转 PDF 改用 iOS 原生 WKWebView 渲染，替换旧的手写解析器 + 逐字绘制方案",
            "完整支持 CSS / Flex / Grid / 字体 / 内联图片，排版与网页一致，彻底解决文字超界、样式丢失、布局错位",
            "注入打印友好样式（A4 页面、图片限宽、长文本自动折行、图表/标题防跨页），并改用系统分页引擎自动分页",
            "微信公众号文章（图片已内联为 Base64）自动受益，离线排版更贴近原文"
        ]),
        Release(version: "1.8.0", date: "2026-12-20", title: "全设备界面适配：iPhone / iPad / 折叠屏", changes: [
            "改用 size class 驱动布局：iPhone 与折叠屏外屏单栏，iPad 与折叠屏内屏（半开/展开）自动双栏，不再按机型或方向写死",
            "宽屏内容限宽居中，避免 iPad / 折叠屏内屏上被拉成极宽长条；底部操作栏改用安全区容纳，单双栏均不遮挡内容",
            "iPhone 横屏采用紧凑横向布局，节省纵向空间；品牌圆环改为按可用宽度自适应并支持系统动态字体，小屏不溢出、大屏不过大",
            "任务行图标、提示条等组件跟随动态字体缩放，长文本自动换行；移除所有 UIScreen.main 屏幕尺寸假设"
        ]),
        Release(version: "1.7.3", date: "2026-12-20", title: "修复 PDF 转 Office 内容缩小、与原文档不一致", changes: [
            "修复 PDF 转 DOCX/PPTX/XLSX 后页面内容被缩小约一半、偏移到页面中下部的问题",
            "根因：旧渲染器把已乘倍率的像素尺寸当作画布 point 尺寸，又叠加 UIGraphicsImageRenderer 默认的 3x 缩放，导致内容和画布坐标系错位、只画到约 1/2",
            "重写渲染器：画布用 PDF 原始 pt 尺寸，像素倍率统一交给 format.scale 控制，绘制目标矩形与画布使用同一坐标系，输出与原页面 1:1 对齐",
            "同时保留对 /Rotate 旋转标记的正确处理，正向与旋转页面均与原文档一致"
        ]),
        Release(version: "1.7.2", date: "2026-12-20", title: "彻底修复 PDF 旋转页面倒置", changes: [
            "再次修复带旋转标记的 PDF 转 DOCX/图片后整页倒置：1.7.1 的补偿方案在真机无效",
            "根因：PDFPage.rotation setter 不改变底层绘制方向，且 iOS 上 PDFPage.draw 对 /Rotate 处理不可靠",
            "改用 Apple 官方 QuartzDemo 的 CGPDFPage + getDrawingTransform 渲染，自动应用页面旋转，输出恒为正向",
            "覆盖 PDF→Office、PDF→图片、PDF 压缩、各格式转 PDF 的全部页面渲染路径"
        ]),
        Release(version: "1.7.1", date: "2026-12-20", title: "修复 PDF 旋转页面转换倒置", changes: [
            "修复带 /Rotate 旋转标记的 PDF（如扫描件、准考证）转出后整页倒转/侧倒的问题",
            "根因：iOS 上 PDFKit 逐页绘制时不会自动应用页面旋转标记，旧代码直接按原始方向画出",
            "新增统一 PDF 页面渲染器：先按未旋转方向绘制，再按页面角度手动旋正，横竖版页面均正确",
            "覆盖 PDF→Office、PDF→图片、PDF 压缩、以及各格式转 PDF 所引用的全部页面渲染路径"
        ]),
        Release(version: "1.7.0", date: "2026-12-20", title: "PDF 转 Office 高保真引擎", changes: [
            "调研 GitHub 高星项目（pdf2docx 3554★、PyMuPDF 11355★、pdf2pptx 87★），移植其逐页版面保真思路",
            "彻底替换旧 PDF→DOCX 纯文本低保真实现：现在每页以 144 DPI 原样嵌入 Word，页边距为 0、页面尺寸匹配，文字/表格/图片/公式/印章版式 100% 还原",
            "PDF→PPTX 升级：演示文稿比例取 PDF 首页，后续页等比缩放居中，不再固定 16:9 拉伸变形",
            "新增 PDF→XLSX：每页生成一个工作表，页面图片原样嵌入，打印区域与页面设置匹配原 PDF",
            "三种 Office 输出均为高保真图片版：优先还原页面版式，Office 内文字不可直接编辑；全程本地离线"
        ]),
        Release(version: "1.6.3", date: "2026-12-20", title: "彻底修复用 Filee 打开文件进不来", changes: [
            "根因确认：之前分享扩展声明了「支持文件」，导致选 Filee 打开文件时命中扩展沙盒，文件根本没落到主 App 的 Documents/Inbox（Filza 查 Inbox 为空即为证据）",
            "自签环境下扩展沙盒与主 App 隔离，App Group/回跳/剪贴板全断，所以文件永远传不到主 App、打开 Filee 也无任何操作",
            "修复：移除分享扩展的文件支持，文件统一走系统 document open——系统把文件复制到 Documents/Inbox，App 扫描该目录导入，不依赖任何跨进程通道",
            "首页新增「检查外部文件」按钮，手动触发扫描 Inbox + 剪贴板 + 深链，任何时机遗漏都能一键导入",
            "修复 document open 时 file URL 指向已被移走的 Inbox 文件导致重复入队、转换失败的问题"
        ]),
        Release(version: "1.6.2", date: "2026-12-19", title: "修复用其他应用打开文件无反应", changes: [
            "修复「用其他应用打开」选 Filee 后文件进不来、手动打开 App 也无法操作的根本问题",
            "根因：系统把文件放到 App 的 Documents/Inbox，但冷启动时 URL 回调会丢失、代码也没扫描该目录",
            "新增 Inbox 自动扫描：App 启动 / 回到前台 / 进首页时主动读取 Inbox 里的文件并加入转换队列",
            "覆盖 Word/PDF/图片/EPUB/CEB 等全部格式，无需再手动复制粘贴，打开 Filee 即自动就位"
        ]),
        Release(version: "1.6.1", date: "2026-12-19", title: "彻底修复分享文件无法导入", changes: [
            "修复自签环境下「用 Filee 打开/分享」所有格式文件都只能看到分享面板、无法跳转、手动打开也无文件的根本问题",
            "根因：分享扩展与主 App 是两个独立沙盒，App Group / URL 回跳 / 剪贴板路径在自签下全部失效，主 App 读不到扩展沙盒里的文件",
            "解决方案：分享面板点 Filee 后，点「复制文件内容」——扩展把文件内容编码进剪贴板；打开 Filee 点「从剪贴板导入」即可还原真实文件并转换",
            "网页文章分享流程保持不变；支持 Doc/CEB/EPUB/HTML/PDF 等全部格式文件经分享导入"
        ]),
        Release(version: "1.6.0", date: "2026-12-19", title: "EPUB 电子书转 PDF", changes: [
            "新增 EPUB 电子书转 PDF：按 OPF/spine 阅读顺序逐章排版，保留标题、图片与章节分页",
            "支持 EPUB 转为 PDF / TXT / MD，封面与插图一并渲染，全程本地离线",
            "移植自 GitHub 高星 EPUB 工具（readium / e2m）的解析思路，复用现有高保真排版引擎"
        ]),
        Release(version: "1.5.2", date: "2026-12-19", title: "分享导入改版（自签可靠）", changes: [
            "自签环境自动回跳不生效：分享面板新增「复制文章链接」按钮，复制链接必成功",
            "首页新增「从剪贴板导入」按钮，手动打开 Filee 后点它即可导入分享的文章/文件",
            "修复 iOS 16 静默读取剪贴板被拦截导致「手动打开也不导入」的问题",
            "兼容直接复制的纯文章链接，不再依赖 URL Scheme 回跳"
        ]),
        Release(version: "1.5.1", date: "2026-12-19", title: "修复分享回跳", changes: [
            "修复微信分享选 Filee 后「闪一下回微信、不进 App」：扩展改为显示明确的「打开 Filee」按钮，由点击触发回跳",
            "自动回跳失败时不再直接关闭扩展，保留按钮并提示可回主屏幕手动打开",
            "补齐冷启动与深链回跳时的剪贴板读取，自签环境内容不再丢失"
        ]),
        Release(version: "1.5.0", date: "2026-12-19", title: "分享体验与版本日志", changes: [
            "分享给 Filee 后，首页新增明显的处理状态提示，明确显示「已收到 / 正在抓取 / 已入队 / 失败」",
            "分享结果提供「立即转换」「重试」「关闭」入口，不再只看到空队列",
            "新增冷启动 URL 兜底，分享扩展回跳更可靠",
            "加入版本号显示与更新日志，点击版本号即可查看各版本功能演进"
        ]),
        Release(version: "1.4.0", date: "2026-12-19", title: "分享扩展与数据驱动网页", changes: [
            "新增 Share Extension，微信 / 浏览器等 App「用其他应用打开 / 分享」可直接选 Filee",
            "支持 JS 数据驱动型 HTML：正文藏在脚本数据里的网页也能完整转出",
            "修复 HTML 转 PDF 文字超界与显示不全（跨片段累积宽度 + 自动缩放兜底）",
            "微信公众号文章分享链接可通过深链回跳自动抓取"
        ]),
        Release(version: "1.3.0", date: "2026-12-18", title: "网页与富文本保真", changes: [
            "新增微信公众号文章转 PDF：自动抓取正文与图片、图片内联、离线可读",
            "新增 HTML 转 PDF，复用富文本解析器还原标题 / 字号 / 颜色 / 表格 / 图片",
            "HTML 转 PDF 清洗隐藏样式、解除越界样式，修复显示不全",
            "多张图片可合并为单个 PDF"
        ]),
        Release(version: "1.2.0", date: "2026-12-17", title: "文档保真与外部打开", changes: [
            "Office / HTML / TXT 转 PDF 提升版面保真：字号、粗斜体、颜色、对齐、缩进、表格框线、图片与页边距",
            "支持其他 App 通过「打开方式」把文件交给 Filee 并直接转换",
            "补充 CEB / CEBX / Markdown 等格式的打开方式注册"
        ]),
        Release(version: "1.1.0", date: "2026-12-16", title: "专业格式与解析引擎", changes: [
            "新增 DOC（Word 97-2003）与北大方正 CEB / CEBX 版式文档转 PDF",
            "内置 CEB 离线解析引擎，修复多份真实样本的解密与空白页问题",
            "修复真机导入文件「打开」按钮置灰，改用原生文档选择器"
        ]),
        Release(version: "1.0.0", date: "2026-12-15", title: "首个可用版本", changes: [
            "基于 Filee 的本地离线文件互转：图片、PDF、视频、音频与常见 Office 文档",
            "支持从「文件」App 与相册导入，按文件类型智能筛选可用目标格式",
            "加入 App 图标；全程本地处理，文件不上传任何服务器"
        ])
    ]

    /// 当前 App 版本（来自 Bundle 的 CFBundleShortVersionString）
    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.8.2"
    }

    /// 当前构建号
    static var currentBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }
}
