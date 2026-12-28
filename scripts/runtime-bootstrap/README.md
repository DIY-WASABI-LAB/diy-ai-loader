# runtime-bootstrap 运行时交付层

第 15 章。把适配器识别层往下推进到“可自举、可修复、一键加载”的运行时交付层：结构化清单、安装状态缓存、安全下载/校验/解压、原子安装、任务队列规划、外部运行时进程记录、离线包导入导出与 UI 动作映射。

## 目录文件

| 文件 | 作用 |
|---|---|
| `runtime-manifest.json` | 结构化运行时清单：id/类别/版本或 commit/平台/官方 URL/哈希/体积/归档类型/可执行文件/健康检查/作用域/许可/安装目录/是否便携/是否内置/本机已安装路径 |
| `RuntimeBootstrap.ps1` | 纯函数与流程函数模块：清单 schema、安装状态、哈希、磁盘估算、解压安全、原子安装、任务拓扑、转换环境、外部进程托管、离线包导入导出、UI 动作映射 |
| `offline-pack.ps1` | 离线包导出 / 导入 / 修复计划命令行入口 |
| `..\..\tests\runtime-bootstrap-test.ps1` | 无界面自动化测试（157 断言） |

## 离线包用法

### 导出（仅已安装、可便携组件；不含模型权重与 Token）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\offline-pack.ps1 -Mode Export `
  -Ids llamacpp-engine,sdcpp-engine -Dir D:\offline-runtime -WholeDir
```

- `-WholeDir`：按组件 `installDir` 整目录导出，默认排除 `*.gguf/*.safetensors/*.onnx/*.bin/*.pt/*.pth/*.ckpt` 等权重与用户数据；不加则只导出 manifest `localPaths` 显式登记的小文件。
- 生成 `offline-manifest.json`：每条记录相对 `installDir` 的路径、SHA256、字节数、目录根、来源；
- 不导出数 GB 模型权重，不导出用户 Token/密钥。

### 导入（先校验清单与逐文件哈希；两种模式分别处理）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\offline-pack.ps1 -Mode Import `
  -Dir D:\offline-runtime -TargetRoot <装载器目录>
```

- 清单条目拒绝 `..`、绝对路径、UNC；`archivePath` 与 `relPath` 均单独校验，解析后物理路径必须仍在离线包目录内；安装目标限定在 `TargetRoot` 内，防止恶意清单穿越。
- 按 manifest 条目逐文件校验哈希与字节（不再只取暂存目录第一个文件比对）。
- **`directory-full`（WholeDir 整目录包）**：暂存整目录→核对文件数/总字节与清单一致→原子替换目标目录；失败保留旧目录并写旁证。
- **`file-overlay`（localPaths 零散文件包）**：按 `relPath` 逐文件**合并覆盖**到现有 `installDir`，不删除未被包内列出的其他文件；覆盖前旧文件复制到时间戳备份目录，哈希/复制失败按备份回滚本次覆盖；目标不存在时状态标 `partial`，不声称完整引擎已安装。
- 文件按组件 `installDir` 映射回项目真实目录（如 `<TargetRoot>\runtime\llamacpp-vulkan\...`），不落到 `runtime-<id>` 旧根；重复导入幂等。

### 修复计划（CLI 概览）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\offline-pack.ps1 -Mode Plan
```

输出组件就绪概览、`Get-ModelRepairPlan` 任务队列与 `Get-RtUIActions` 可用动作。

## 清单状态口径

- `installed-local`：本机已安装，入口文件已算真实 SHA256；DLL/运行库束未逐文件登记，发布前补全。
- `unverified`：未取得离线安装包，`sha256=null`，官方 URL/SHA/体积待发布前固定；**禁止伪装已验证**。
- `portablePackage=null`：外部运行时尚无可核实便携发行版，不输出“可一键下载/可一键安装”。

## 边界（本轮未完成 / 未联调）

- **UI 接入有限**：托盘上下文菜单有两项真实动作——“运行时自检 / 修复计划”“打开日志 / 模型目录”（后者优先 `explorer /select` 选中引擎输出日志，其次启动日志，日志不存在再打开模型/脚本目录）；模型详情区/高级面板专用按钮、BlockLaunch 弹窗内“重试/选离线包/打开日志”一键闭环尚未接入主界面。未在密集 WinForms 布局上硬加控件，未做真实 GUI 点击验收。
- **下载续传未联网联调**：Range 偏移/请求头/206 追加/200 重下已由 `Save-RtDownloadStream` 分块流式写盘并有合成用例；真实 HTTP 分支未在联网环境实测，下载器仍为 `streaming-dry-run-untested`，未生产验证，不表述为已支持大文件断点下载。
- **外部进程托管**：已具备重复启动检查、`ArgumentList` 数组传参、后台线程直读 stdout/stderr 写日志、state 记录与 PID/路径校验停止；用临时 pwsh 进程验证日志落盘，未启动真实 Ollama/ComfyUI 等大服务。
- **VC++ 前置检查未实现**：注册表/`vcruntime140.dll` 版本检测与官方提权安装脚本生成动作本轮未做，不得称“系统前置检查已通过”。
- 未联网下载大组件、未实机转换大模型、未联调外部服务。
