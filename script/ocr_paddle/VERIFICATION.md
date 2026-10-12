# 2026-10-12 本机验证

- 机器：Apple Silicon Mac，16 GiB 统一内存；模型存储卷 `/Volumes/code`。
- Python：uv 创建的 CPython 3.12.12。
- 固定依赖：PyTorch 2.10.0、Transformers 5.3.0、Pillow 12.1.1；完整解析锁见 uv.lock。
- 模型：PaddlePaddle/PaddleOCR-VL-1.6，revision `c5630abae1d940eafe0697512a0325494b02ab42`，HF cache 约 1.8 GiB。
- 实际设备：`mps`；权重 float16、SDPA attention、启用 KV cache。
- 9 项 unittest 通过：spotting 解析、原图坐标、残缺／非法输出、图片输入，及 fake-engine HTTP 契约、Origin拒绝、体积限制、错误脱敏。

## 真实模型 smoke

合成白底横排日语图 720×200，Hiragino W3 44px，原文：`日本語の文字を読みます。`

实际输出完整一致，框为 `[34.56,49.4,496.8,44.8]`，竖排 false。

独立首次进程调用总耗时 40.64s（包含首次模块初始化与模型加载），generation 13.82s。

随后真实 HTTP 进程：

| 请求 | HTTP 总耗时 | generation |
|---|---:|---:|
| 新服务首次请求 | 14.72s | 4.33s |
| 已加载模型第二请求 | 3.51s | 3.49s |

这组时间对应一行合成图，不代表整页漫画速度。系统文件缓存、MPS首次初始化会影响冷启动差异。

`GET /health` 首次返回 unloaded/cold=true，推理后 mps/cold=false；非法请求返回400且不泄露异常信息。

推理只在本机，模型公开权重下载自 Hugging Face，没有上传测试图或用户图。尚未测完整文档解析、CPU性能、多行竖排漫画准确率；同图Provider比较由Niratan侧执行。

## 整图失败与受限配置修复

首次使用官方示例的1.6M像素预算和eager attention，1200×900固定合成图请求约122秒后失去连接。服务退出码134，日志是MPS Metal compiler assertion：`Unable to reach MTLCompilerService`。没有可捕获的Python异常，不把它描述为已确证OOM；同期系统卡顿说明配置不适合当前机器。

改用Transformers明确支持的SDPA、409600像素预算、取消2倍放大。实际模型处理图728×532（metadata processedSize），原图输出仍1200×900。独立重新启动推理总15.24s，generation5.15s，正确识别三句：

- 今天はいい天気ですね。
- 漫画を読んで日本語を勉強します。
- 明日も一緒に頑張りましょう。

新配置签名 `no-upscale-smart-resize-409600-v1`，metadata同时记录attention、maxPixels、dtype。它是用于本机的预算配置，缩小后可能漏掉细小文字；与其他引擎比较必须保留这一差异。前述单行时间属于旧eager配置，不能直接当作新配置速度。

修复后的真实HTTP连续同图验证：新进程首请求10.58s，第二请求3.34s（第二次generation3.32s），均返回三句正确与728×532处理尺寸；推理后health为mps/cold=false，服务仍存活。PID87137的RSS单点快照494528 KiB，不能代替Metal总内存或峰值测量。最终服务会话32158。
