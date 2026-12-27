# EverythingMac

原生 macOS 文件名搜索应用。用 SwiftUI 和 AppKit 显示英文界面，使用 POSIX 扫描目录、FSEvents 跟踪变化。只索引路径（包含名称）、目录标志、文件大小及修改时间。应用运行时不联网，不读取文件正文，不依赖 Spotlight、外部搜索进程、数据库或第三方库。

## 构建与启动

需要 macOS 13 或更高版本、支持 Swift 5.10 的工具链和 macOS SDK。打包还需要 Python 3、Pillow 9.1 或更高版本、iconutil 和 codesign。无需生成 Xcode 工程。

在仓库根目录执行以下命令。

```sh
swift build
Scripts/build-app.sh
open .build/app/EverythingMac.app
```

脚本会优先使用当前 Python 的 Pillow。缺失时会在 .build/icons-env 创建独立虚拟环境，首次通过 pip 安装 Pillow 需要访问包源。离线构建可用 PYTHON 指向已安装 Pillow 的 Python。图标源为 Assets/AppIconSource.png，缺失时脚本会绘制原创图标。标准 iconset、预览和 icns 位于 .build/icons/。

默认使用钥匙串中的 EverythingMac 签名身份。找不到时会提示并回退到临时签名。可自行指定身份，或显式选择临时签名。

```sh
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" Scripts/build-app.sh
SIGN_IDENTITY=- Scripts/build-app.sh
codesign --verify --strict --verbose=2 .build/app/EverythingMac.app
```

Bundle ID 为 local.everythingmac.app。应用未启用沙盒。临时签名的应用重新构建后可能需要重新授予完全磁盘访问权限。签名验证只检查本地包的完整性，打包脚本不执行公证。

### 分享前检查

打包脚本只处理应用包内的可执行文件副本。签名前用 `strip -S` 清除调试符号，并移除指向本机开发工具的绝对运行库搜索路径。系统框架和系统库路径会保留。签名后脚本检查包内文件清单、本机目录、用户名、主机名、邮箱及私钥标记。检查失败会停止发布，保留原来的应用包。

只分享 `.build/app/EverythingMac.app`。其余 `.build` 内容仍可能含有本机路径。证书签名可能公开证书持有人和团队信息。如需避免附带证书身份，可使用 `SIGN_IDENTITY=-`。可独立复查最终产物。

```sh
python3 Scripts/verify-app.py .build/app/EverythingMac.app
codesign --verify --strict --verbose=2 .build/app/EverythingMac.app
```

## 使用

首次启动自动枚举可浏览的非隐藏本地卷。底栏显示当前扫描范围、累计条数和索引状态。有效快照可以直接恢复。点击 Reindex 或在 File 菜单选择 Reindex All（⇧⌘R）可重新扫描。快照损坏、版本不兼容、为空或缺失时也会重建。

搜索框自动聚焦。输入后等待 80 毫秒再查内存。空查询按当前筛选显示排名最高的条目。结果先按完整名称、名称前缀、其余命中排序，同级目录优先，再比较路径的 UTF-8 长度。界面最多返回 100 条，点击表头只对这批结果重新排序。底栏显示的是本次返回数。

Path 列优先使用可用宽度，路径最多显示两行。两行仍放不下时，中间用省略号代替，保留开头和文件名末尾。悬停可查看完整路径，右键 Copy Path 复制的也是完整路径。

内存中相邻的同目录条目共享父路径。文件名按连续三个 UTF-8 字节建立位图，每次可筛选 64 条，再用原始字节确认命中。目录筛选通过二分查找限定扫描范围。文件变更后，如果上次命中的基础条目仍然有效，同一查询只需重新检查增量记录。内存结构在加载时生成，现有 EMIDX v1 快照可直接使用。

普通子串匹配会同时检查八个候选起点的首尾字节，再逐字节验证可能命中的位置和单词边界。AppKit 负责文本输入，SwiftUI Table 按窗口可用空间布局。结果刷新时复用单元格，按文件路径保留多选。输入过短或没有匹配时会隐藏表格并清空选择，保留至多一页单元格供下一次搜索复用。

| 示例 | 匹配范围 |
| --- | --- |
| budget | 名称包含 budget，包括扩展名。不会因上级目录叫 Budget 就命中 Plan.pdf |
| path:budget | 完整绝对路径包含 budget |
| file:invoice path:ClientA | ClientA 路径下名称含 invoice 的文件 |
| folder:docs | 名称含 docs 的目录 |
| receipt-*.pdf | 以 receipt- 开头、以 .pdf 结尾的名称，星号可以匹配空串 |
| -w report | report.pdf 和 myreport-report.pdf，排除 report_2025.pdf 和 中文report.pdf |
| Report path:Docs -i -w | 名称和路径中的词都区分大小写，并检查完整单词边界 |
| -i -w file:Report*.pdf path:*/Docs/* | 严格区分大小写，两个通配符词分别匹配整个名称和路径 |
| -w go | 短词的完整单词搜索 |

- 空白分词，所有条件同时满足。file:、files:、folder:、folders: 可单独使用。最后出现的类型生效，各名称词保留。
- 独立选项 -i 表示**区分大小写**，-w 表示完整单词。选项可放在任意位置，file:-w 会查找字面量 -w。星号词始终匹配整个字段，忽略 -w。
- 界面要求至少一个词去掉星号后达到 3 个字符。空查询、纯类型、只有选项、开启 -w 且有非空无星号词时豁免。不同词的长度不累加。
- 默认忽略 ASCII 大小写。非 ASCII 查询词做 Foundation 大小写及变音符折叠，候选只即时折叠 ASCII 字节。可直接查中文，不保证所有 Unicode 重音变体都等价。

Filters 可按类型、单个 Search in 目录和多个 Skip directories 筛选。折叠后仍然生效。Clear All 保留查询文本，退出时会话筛选重置。Excluded 管理永久排除规则，新增会从索引移除该目录及后代，移除规则后只补扫对应子树。排除优先于包含。

双击或用右键 Open 打开一个项目。Reveal in Finder 在 Finder 中选中项目，Copy Path 复制绝对路径。Move to Trash 作用于选中项，同时选择父目录和后代时只处理父目录。失败项目保留并显示错误，不会回退到永久删除。

## 权限和数据

程序以 ~/Library/Mail 是否可读作为提示依据。提示可能受 Mail 目录是否存在影响。需要索引受保护位置时点击 Open Settings，在“隐私与安全性 → 完全磁盘访问权限”中添加或启用 EverythingMac。按系统要求重新启动应用并执行 Reindex All。单个目录不可读不会中断其他目录的扫描。

- 快照位于 ~/Library/Application Support/EverythingMac/index.emidx，采用 EMIDX v1 路径前缀编码和按列存储。LZFSE 压缩有收益时才启用。快照含有文件名和路径，应按个人数据保管。
- 永久排除位于 ~/Library/Application Support/EverythingMac/excluded-directories.json，为原子写入的绝对路径字符串数组。
- 全量扫描和永久排除变更完成后立即保存。普通事件处理后即可搜索。事件批次结束时，距上次加载或保存至少 60 秒且累计变更达到 5,000 条才自动合并。正常退出会等待未保存的变更写完。
- 内置跳过 /System、/usr、/private/var、go/pkg 子树，以及 node_modules、.git、Caches 等目录。完整清单见 [Paths.swift](Sources/EverythingMacCore/Paths.swift)。不跟随符号链接。应用、框架和 Xcode 工程等包只记录外层。普通隐藏文件可搜。
- FSEvents 从开始监听的时刻接收新事件。应用关闭期间或全量扫描期间发生的变化可能需要通过 Reindex All 补齐。系统报告事件丢失时自动重建。

## 验证

先检查工具链。仅当选中了完整 Xcode 且以下 XCTest.framework 存在时运行对应的筛选测试。若只有 Command Line Tools 且缺少 XCTest，跳过 XCTest，记录原因并继续构建与签名验证。

```sh
xcode-select --print-path
swift --version
test -d "$(xcode-select --print-path)/Platforms/MacOSX.platform/Developer/Library/Frameworks/XCTest.framework"
```

按涉及的模块选择命令运行。

```sh
swift test --filter SearchTests
swift test --filter AcceleratedSearchTests
swift test --filter IndexTests
swift test --filter RankingTests
swift test --filter FileSystemTests
```

测试使用独立快照、合成路径和 /private/tmp 下的专用样本。RankingTests 使用 125,123 条基础记录与增量记录，逐项对照参考全排序的前 K 项。FileSystemTests 会监听临时目录，并把一个带随机名称的 EverythingMac-trash-test- 样本文件夹移到废纸篓。测试不会操作现有个人文件。

建议在目标 Mac 上按下列步骤完成交互验收。

1. 启动后观察首次建索引和进度。重建过程中再次按 ⇧⌘R，确认最终只显示最近一次结果。退出再打开，确认快照恢复。
2. 在专门创建的样本目录中准备名称相近的文件，验证普通词、路径词、单词边界和通配符。点击 Size 和 Modified 两次，核对排序方向与返回集合。
3. 在 Filters 选择 Files 并跳过两个目录，收起面板后计数应为 3。输入 folder:docs 应提示冲突，Clear All 后重新显示目录结果。
4. 在 Excluded 排除样本 App 目录，检查相邻的 Apple 目录仍可搜索。移除排除后观察子树恢复。新建、重命名和移走样本，等待几秒核对增量结果。
5. 仅对临时样本验证双击、Finder 定位、复制路径、父子多选移到废纸篓和无权限时的错误提示。分别检查深浅外观和“减少动态效果”。

构建产物和个人索引已列入 .gitignore。

## 搜索性能复测

在项目根目录执行以下命令。生成数据和测量搜索使用两个独立进程，避免构造测试路径时的临时内存影响搜索测量。

```sh
mkdir -p .build/search-benchmark
swiftc -parse-as-library -O -whole-module-optimization \
  Sources/EverythingMacCore/*.swift Scripts/benchmark-search.swift \
  -o .build/search-benchmark/measure
.build/search-benchmark/measure --prepare
.build/search-benchmark/measure
```

脚本在 `.build/search-benchmark` 下生成 100 万条合成路径的独立快照，不读取个人索引。先查基础索引，再更新 2,000 条记录并重复测量。每组轮换 12 种查询，每次最多返回 100 条。预热一次后取 7 轮的中位数。每组的 `suite` 行给出整轮耗时和进程 CPU 时间，单位为毫秒。RSS 和峰值内存单位为 MiB。测量范围是搜索核心，不含界面的输入防抖和表格渲染。合成查询结果会写入同目录的 `results.txt`，便于对比版本。

### 整个应用的复测方法

1. 使用发布包，保留文件监听与默认上限。加载完成后先测 30 秒空查询，再保留 `library` 的结果测 120 秒。
2. 在搜索框里用 ⌘A 替换上一个词，逐字输入 `search`、`report`、`readme`、`folder`、`script`、`source`、`system`、`config`、`helper`、`change`。每键按住 220 毫秒。记录各词从全选到最后一次松键的时间，单独核对结果，不将组间等待或自动化读取列表的时间计入搜索。
3. 清空输入，等默认结果恢复，再测 30 秒。每 100 毫秒读取一次进程累计用户态和内核态 CPU 时间、Physical Footprint 和 RSS。以单核 100% 计算各段 CPU 时间增量之和占采样时长之和的比例。CPU 峰值取各段内约 1 秒滑动窗口的最大值。两种内存口径分别统计，不相加。记录实时索引条数，文件变更会引起波动。
