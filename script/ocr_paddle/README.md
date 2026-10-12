# PaddleOCR-VL 1.6 本地 Provider

这项服务使用官方 Transformers `Spotting:` 模式，同时生成文字和文字区域；不是包含 PP-DocLayoutV3 的完整文档解析管线。模型权重和 uv 环境放在移动硬盘，不会发送图像到 Hugging Face。

## 安装与运行

```sh
cd /Volumes/code/code/Niratan/script/ocr_paddle
uv venv --python 3.12 /Volumes/code/.niratan-ocr/paddle-vl-1.6/.venv
UV_CACHE_DIR=/Volumes/code/.niratan-ocr/uv-cache UV_PROJECT_ENVIRONMENT=/Volumes/code/.niratan-ocr/paddle-vl-1.6/.venv uv sync --frozen
HF_HOME=/Volumes/code/.niratan-ocr/paddle-vl-1.6/hf /Volumes/code/.niratan-ocr/paddle-vl-1.6/.venv/bin/python -c 'from huggingface_hub import snapshot_download; snapshot_download("PaddlePaddle/PaddleOCR-VL-1.6", revision="c5630abae1d940eafe0697512a0325494b02ab42", ignore_patterns=[".eval_results/*"])'
/Volumes/code/.niratan-ocr/paddle-vl-1.6/.venv/bin/python server.py
```

默认监听 `127.0.0.1:19086`。`--device auto` 在 PyTorch 判断 MPS 可用时使用 MPS，否则 CPU；`--device mps` 不可用时明确失败，不静默回退。第一次 POST 加载模型，后续复用；退出服务释放模型内存。模型加载只读本地缓存，推理期间不会下载权重。当前采用 SDPA attention、409600 像素上限，取消官方示例的2倍放大，以控制16 GiB Mac内存；这是本地预算版本，不能与官方1.6M像素预算混为同一配置。

## 配置远程服务地址

Niratan 的「外部窗口 OCR」与「OCR 图片对比」可设置共享、持久保存的 PaddleOCR 服务地址，默认为 `http://127.0.0.1:19086`。填写 HTTP(S) 主机地址与端口即可，例如 `https://itx.example.com`；客户端自动请求 `/recognize`，地址不接受账号密码、额外路径、查询参数或 fragment。截图会发送到用户填写的服务器，客户端拒绝所有 HTTP 重定向，不会自动启动服务。

脚本默认监听回环；将脚本部署到 ITX 并保留默认监听时，可在 Mac 上使用 SSH 隧道访问它（将 `user@itx` 替换为实际 SSH 用户和主机）：

```sh
ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:19087:127.0.0.1:19086 user@itx
```

然后在 Niratan 填写 `http://127.0.0.1:19087`。使用其他 HTTP(S) 地址时，须自行部署兼容该 HTTP 契约的服务或反向代理；客户端地址配置本身不包含远程安装、连接或模型下载。

## HTTP 契约

`GET /health`：`provider`、`mode=spotting`、`modelRevision`、实际 `device`、`cold`。加载前 device 为 `unloaded`，首次成功识别后 cold 为 false。

`POST /recognize`，`Content-Type: application/json`：

```json
{"image":"BASE64_PNG", "rightToLeft":true}
```

返回原图 width、height，blocks 中每个元素含 `box: [x,y,width,height]`、`text`、`isVertical`，以及 metadata（modelRevision、device、dtype、mode、inferenceSeconds、maxPixels、attention、inputTransform、processedSize）和 rawText。坐标是原图左上原点像素，不是模型缩放处理图；processedSize 显式返回模型输入的宽高。inputTransform 签名 `no-upscale-smart-resize-409600-v1` 必须纳入比较报告／缓存键。文字区域采用四角坐标的轴对齐包围框；竖排由框形状估计。服务保持模型输出顺序，Niratan 使用统一的阅读顺序处理；rightToLeft 由请求携带供共同接口使用。生成失败、缺失定位 token 或未到 EOS 不会当作空识别成功。

图片上限 20 MiB、40 MP，HTTP JSON body 上限 28 MiB，返回上限 4 MiB。无 CORS，拒绝带 Origin 的 POST，服务只能监听回环。单线程最多一个推理任务；客户端应顺序请求，并设置至少 150 秒超时。生成最多 2048 个 token、120 秒（Transformers 的 max_time 在当前生成步结束后检查，不是进程级硬中断）；复杂整页可能被截断而返回 502。

健康查询在推理时排队。`400` 请求无效，`502` 生成内容无效或不完整，`503` 模型不可用。HTTP 错误不返回内部路径或异常细节。

## 验证

```sh
/Volumes/code/.niratan-ocr/paddle-vl-1.6/.venv/bin/python -m unittest -v
```

测试涵盖官方封装格式和兼容的文本＋八坐标格式、原图比例、竖排、空结果、残缺／越界／退化框、图片校验。性能与实际 MPS 验证记录见 `VERIFICATION.md`。

官方来源：

- https://huggingface.co/PaddlePaddle/PaddleOCR-VL-1.6 （Transformers v5、spotting 预处理规范）
- https://github.com/PaddlePaddle/PaddleX/blob/develop/paddlex/inference/pipelines/paddleocr_vl/uilts.py （定位 token 使用 0–1000 归一化坐标）

尚未加入随系统启动、模型下载界面或服务管理 UI；只实现当前 Provider 比较所需的本地入口。
