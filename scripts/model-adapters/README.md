# model-adapters 通用适配脚本

本目录为模型装载器的通用适配层脚本与清单，配合主脚本 `模型装载器.ps1` 内的
`Get-ModelAdapterCatalog` / `Resolve-ModelRuntimePlan` / `Get-ExternalRuntimeCatalog` /
`Find-ExternalRuntimeInstall` / `Get-ExternalRuntimePlan` 决策函数使用。

## 边界（先读）

- 不承诺任意后缀、任意全新架构可执行；无法支持的架构在 `adapters-manifest.json` 的 `gaps` 与矩阵中明确列缺口。
- 源模型目录只读，不覆盖、不改写；转换产物默认落到 `<装载器目录>\模型转换缓存\<源名>-<8位短指纹>\`（根目录可用环境变量 `DIYAI_CONVERSION_CACHE` 覆盖）。
- 依赖未就绪、转换器未捆绑、外部引擎未启动时，状态必须是 `needs-deps` / `needs-converter` / `external-only` / `adapter-missing` / `experimental`，不能伪装成可启动。
- **目录模型尚无 WinForms 目录浏览按钮**；当前通过粘贴目录路径或转换脚本参数进入，未做图形选择闭环。
- 外部运行时只做安装探测、探活与命令预览；**进程托管与 GUI 配置未完成**，不自动启动外部进程。
- 未做真实 WinForms 按钮点击；本目录脚本先提供可复核的命令模板、状态 JSON 与 dry-run 计划。

## 文件

| 文件 | 作用 |
|---|---|
| `convert-hf-to-gguf.ps1` | HF Transformers 目录 → GGUF 计划/执行；记录快速指纹、源 SHA256、依赖、argv、产物哈希与日志 |
| `convert-diffusers-to-sdcpp.ps1` | Diffusers 目录签名识别；只给外部运行时建议与命令模板，不伪造单文件产物 |
| `install-conversion-deps.ps1` / `.cmd` | 转换依赖安装计划；默认不下载，`-Apply` 才执行 pip 安装 |
| `adapters-manifest.json` | 适配器/外部运行时/预留模态/依赖与磁盘估算/缺口清单（结构化证据） |

## 指纹口径（convert-hf-to-gguf.ps1）

- `QuickFingerprint`：名称 + 字节数 + mtime ticks 的快速哈希，DryRun 默认使用，不读大权重。
- `SourceSHA256`：顶层权重逐文件真实 SHA256；DryRun 默认记 `skipped-dry-run`，`-ComputeSourceHash` 或真实执行时计算。
- 产物目录带 8 位短指纹，避免同名模型目录互相覆盖；PS1 `Get-ConversionCacheDir` 基础路径为程序目录内的 `模型转换缓存`，可用 `DIYAI_CONVERSION_CACHE` 覆盖。

## 转换计划（dry-run）示例

```powershell
# 只生成计划与状态 JSON，不读取/改写源权重
& '.\scripts\model-adapters\convert-hf-to-gguf.ps1' -SourceDir 'D:\models\my-llm' -DryRun

# 需要记录真实源 SHA256（小文件可用；大模型留待真实转换阶段计算）
& '.\scripts\model-adapters\convert-hf-to-gguf.ps1' -SourceDir 'D:\models\my-llm' -ComputeSourceHash

# Diffusers 目录：输出外部运行时建议
& '.\scripts\model-adapters\convert-diffusers-to-sdcpp.ps1' -SourceDir 'D:\models\my-diffusers'
```

## 依赖与磁盘估算

- 必要依赖：`transformers`、`gguf`、`torch`、`safetensors`、`numpy`。
- 解释器策略：优先 `py -3.11` / `py -3.10` 项目 venv；工程内兜底 Python 3.13 的旧锁版本 wheel 兼容性未验证，未加 `-Allow313` 前不向 3.13 强装。
- 磁盘区间：约 **290–390 MB**（torch CPU wheel 占大头，transformers 及其余约 40 MB）；`-Apply` 后以站点包实际版本与体积为准。
- torch 走 CPU 索引 `https://download.pytorch.org/whl/cpu`；3.13 若缺 wheel，pip 报错进入 `deps-install-state.json` 的 `Warnings`，不强制降级。
- 本轮未下载大依赖；工程内 Python 3.13.9 为裸标准库，上述依赖均未安装。

## 外部运行时（未托管进程）

Ollama / LM Studio / vLLM / Transformers 服务 / ComfyUI / Diffusers 服务 / GPT-SoVITS / CosyVoice / Fish-Speech
在 `adapters-manifest.json` 的 `externalRuntimes` 中登记默认地址、探针与可执行/脚本名。
- `Find-ExternalRuntimeInstall`：只查 PATH、常见安装目录与显式路径，不做全盘慢扫；通用 `python.exe` 不单独算作安装证据。
- `Get-ExternalRuntimePlan`：综合安装探测 + 探活，输出 `installed-and-alive` / `installed-only` / `remote-alive` / `not-installed-or-down` 与命令模板。
- 这些运行时当前由用户自行启动，装载器只做可达性判断、安装探测与命令预览，未接管进程生命周期。

## 实验性参数族（未实机验证）

`qwen-image`、`flux2`、`ltx`、`minimax-h3`、`ideogram`、`wan2.2-s2v` 仅由 sd.cpp `--help` 声明参数；
本机无对应权重，未实机出图。识别占位显示“实验性(未实机)”，不伪造默认尺寸/CFG/步数；所需 `--llm` / audio encoder / connector
仅作高级额外参数提示，未登记参数不透传。

## 已确认缺口

- 未捆绑 `convert_hf_to_gguf.py`；HF 目录转 GGUF 需先补固定版本转换器。
- Diffusers 反向单文件转换工具未捆绑；当前仅建议外部 ComfyUI/Diffusers。
- STT / 音乐生成 / OCR 只有预留描述符，未接启动链路。
- 目录模型尚无 WinForms 目录浏览按钮；当前粘贴路径或脚本参数进入。
- 外部运行时进程托管与 GUI 配置未完成；未实机联调任何外部服务。
