# 第三方组件与许可说明

本仓库仅包含自有源代码与许可文本，不包含模型权重、运行时二进制与 FFmpeg 可执行文件。完整发布包中的第三方组件适用其原始许可：

- FFmpeg / imageio-ffmpeg：GPLv3，许可文本见 `本地书库/tools/ffmpeg/`（COPYING.GPLv3.txt、FFmpeg-许可说明.txt、imageio_ffmpeg-LICENSE.txt）
- 本地书库前端依赖（如 hls.js）：见 `本地书库/site/vendor/` 内文件头部许可声明
- Python / WebView2 Runtime 等运行环境：随完整发布包分发时适用其各自许可
- 模型引擎（MeanVC2、UVR 等）与模型权重：不随源码仓库分发，使用前请自行确认并遵守原始许可

完整发布包内相关许可文本请以 Release 附件为准。