# OCR Provider 同图比较

本页介绍独立图片比较；外部窗口捕获和划词见 [外部窗口 OCR](EXTERNAL_WINDOW_OCR.md)。自动翻页识别尚未实现。原漫画阅读器的自动选择、Google Lens 授权和缓存保持原逻辑；本地识别通过统一 `MangaOCRProvider` 接口。

## App 使用

1. 菜单 **工具 → OCR 同图对比**。
2. 选择 PNG/JPEG（≤20 MiB、≤40 MP）。此操作不导入漫画库。
3. 若模型放在外置盘，选择“本地模型目录”；本次已准备在 `/Volumes/code/.niratan-ocr/onnx`。目录仅在此窗口有效。
4. 勾选 Provider，选择识别语言和阅读方向，点击“对比图片”。MangaOCR／漫画 CTC 仅接受日语比较。
5. 点击某个 Provider 名称查看该结果的文字框；文字和诊断可选中。完成后可导出 JSON。

Paddle 需要手动启动本地服务，见 [本地服务说明](../script/ocr_paddle/README.md)。比较窗口不自动启动 Python 或下载模型。停止等待会丢弃结果，但已开始的推理可能继续到其自身上限。

OXR 默认不勾选。选择后可填写自部署 Base URL，或选择官方免费 API／SoMark 正式 API；所选图片会上传到该地址。正式 API 密钥按地址保存在 Keychain，免费 API 与无认证的自部署服务无需密钥。整页识别后，OXR 用本机 Vision 检测真实竖列，最多对 8 个区域、16 列补发识别请求，按列的阅读方向补全划词位置；渐进模式逐区域更新，整页模式等待全部完成。补识别失败时保留原段落并记录失败，父段落仍作为完整选句上下文。

## CLI 与安全样本

```sh
# 先使用仓库标准构建生成 ONNX Runtime 绑定产物
./script/build_and_run.sh --instance ocr-providers --data-root "$PWD/.build/ocr-provider-test-data" --verify

# 首次显式安装所选本地模型到移动硬盘；已下载的文件会复用
bash script/compare_manga_ocr.sh \
  --make-fixture /tmp/niratan-ocr-fixture.png \
  --model-dir /Volumes/code/.niratan-ocr/onnx --download-models \
  --output /tmp/niratan-ocr-comparison.json

# 已有图片／模型
bash script/compare_manga_ocr.sh /path/to/image.png \
  --model-dir /Volumes/code/.niratan-ocr/onnx \
  --providers mangaOCR,mangaCTC,appleVision,paddleVL \
  --output /tmp/niratan-ocr-comparison.json

# 不运行模型的契约与调度测试
bash script/compare_manga_ocr.sh --test
```

CLI 只读输入，不写书库／阅读进度／OCR 缓存。输出文件不得与输入图片相同。`--make-fixture` 是显式写入指定位置，使用临时路径；不要指定用户原文件。模型从固定版本下载并经现有 SHA-256 校验。
显式添加 `oxr` 到 `--providers` 才会请求配置的 OXR 服务。

## 如何读结果

- `imageSHA256`：方向校正、sRGB 归一化后可见 RGB 像素及尺寸的 SHA-256。所有 Provider 读取相同归一化画面；模型内部预处理仍然不同。
- `elapsedSeconds`：本次端到端 Provider 耗时，包含当前冷热加载状态，不能直接作为速度排名。
- `output.page`：原图像素坐标（左上原点）、文字块和行信息。
- `metadata`：模型／处理版本签名、实际管线、设备和回退。Paddle 额外记录处理尺寸、像素预算、attention、预处理策略。
- `error`：该 Provider 失败；其他 Provider 继续运行。空成功结果与错误不同。

MangaOCR 的现有管线会把部分横排交给 PP-OCRv6 行识别器。Apple Vision 有漫画检测器时使用裁剪管线，缺失或检测失败时明确记录整页回退；其实际硬件由系统管理。Paddle 仅接入 `spotting`，不含 PP-DocLayout 完整文档解析。

本机 Paddle 校准为 MPS float16、SDPA、409600 像素预算、无二倍放大；原始官方示例的大预算 eager 配置曾触发 Metal compiler 断言。预算下调可丢失细小文字，不能据此声称原分辨率漫画精度。预处理配置加入签名，输出框映射回原图。

## 当前验证边界

2026-10-12：四个真实 Provider 均正确识别同一张 1200×900 三行日语合成图；Paddle 实际处理尺寸为 728×532。自动化覆盖坐标／尺寸拒绝、配置签名、图像方向与哈希、错误隔离、取消、并发排除、HTTP 服务错误与请求上限。

这不是漫画准确率基准；尚未做人工标注的真实漫画、竖排／振假名集合、多轮冷热统计、完整 GPU 内存计量。外部捕获／透明划词层／翻页跟随与真实 Anki 写入不在本轮实现范围。

补充验证：同一640×900窄竖排合成图，四个Provider均正确返回“日本語を勉強する”和“漫画を読みたい”。检测框高显著大于宽，覆盖MangaOCR主识别器路径。最新隔离构建中已实际操作菜单、选择模型目录与图片、运行四引擎、检查框和原文可见并导出JSON；导出文件确认四项成功。未把合成样本扩称为真实漫画精度验证。
