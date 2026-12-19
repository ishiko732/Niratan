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

默认监听 `127.0.0.1:19086`，可用 `--host` 指定监听接口。`--device auto` 依次选择 CUDA、MPS、CPU；显式指定 `--device cuda` 或 `--device mps` 时，设备不可用会失败，不静默回退。CUDA 和 MPS 使用 float16，CPU 使用 float32。启动时加载模型并用内置合成小图完成一次推理，成功后才开始监听；后续请求复用模型。预热失败会退出，由 Windows 任务按现有策略重试。退出服务释放模型内存。模型加载只读本地缓存，推理期间不会下载权重。当前采用 SDPA attention；CUDA 像素上限为 1605632，以保留整页漫画的小字笔画，MPS/CPU 仍为 409600。不会主动把普通图片放大两倍。小裁图继续使用模型原生最小分辨率，不强制提升到整页预算。

## Windows CUDA / Tailscale 部署

将本目录中的 `server.py`、`test_server.py`、`pyproject.toml`、`uv.lock` 放到独立部署目录，并将固定 revision 的 Hugging Face 模型缓存复制到该目录的 `hf/hub`。不要复制 Mac 的 `.venv`；使用 uv 在 Windows 创建环境。锁文件为 Windows 指定官方 PyTorch CUDA 12.8 wheel，需兼容的 NVIDIA 驱动。

```powershell
uv venv --python 3.12
uv sync --frozen
.\.venv\Scripts\python.exe -m unittest -v
$env:HF_HOME = "$PWD\hf"
$env:HF_HUB_OFFLINE = '1'
$env:TRANSFORMERS_OFFLINE = '1'
.\.venv\Scripts\python.exe -u server.py --host 100.77.59.20 --port 19086 --device cuda
```

此示例只监听指定的 Tailscale 地址，不需要 Tailscale Serve。服务没有应用层认证，必须通过 tailnet 访问策略限制账号；本次目标规则为 `src: ["ishiko732@github"]`、`dst: ["100.77.59.20"]`、`ip: ["tcp:19086"]`。若 Windows 防火墙拦截，需由管理员仅放行该本地地址和 TCP 端口。不要将无认证服务绑定到公网接口。Niratan 默认使用 `127.0.0.1:19086`；可在 OCR 页面配置实际服务地址。

## 在 ITX 使用服务

准备目录为 `C:\Users\codexssh\niratan-paddle-ocr`。将 `service.ps1`、`service.cmd` 放在同一目录后，首次在 ITX 的 **ishiko 管理员 PowerShell** 安装：

```powershell
& 'C:\Users\codexssh\niratan-paddle-ocr\service.cmd' install
```

安装器将程序、模型和 Python 复制到受保护的 `C:\ProgramData\NiratanPaddleOCR`，用 uv 从已准备的缓存离线重建环境（复制依赖，不与 SSH 用户的缓存硬链接），并运行测试。`NiratanPaddleOCR` 任务使用安装账户 `ishiko` 的普通权限与 S4U，为自己注册无需密码；`codexssh` 仅能读取正式部署和任务状态，不能修改其运行代码。安装还会开启 Tailscale unattended mode，使无人登录时仍有 tailnet 地址。开机延迟 30 秒启动，失败每分钟重试、最多 3 次；重复启动不创建第二个实例。安装后立即启动。任务直接管理 Python 主进程，停止时不会留下 PowerShell 启动的推理子进程。日志为正式部署目录中的 `service-runtime.log`。

```powershell
& 'C:\ProgramData\NiratanPaddleOCR\service.cmd' start
& 'C:\ProgramData\NiratanPaddleOCR\service.cmd' stop
& 'C:\ProgramData\NiratanPaddleOCR\service.cmd' status
```

在 `ishiko` 的普通终端执行启停；`codexssh` SSH 只能查询状态，不能跨账户停止任务。停止会中断进行中的推理；下次开机仍会自动启动。`powershell -NoProfile -File service.ps1 install -WhatIf` 只预览任务，`powershell -NoProfile -File test_service.ps1` 检查任务配置。任务 XML 自检不能代替重启后的实际验收。

首次复制使用独立副本，需要额外磁盘空间。若依赖安装因磁盘不足中断，清理空间后，在管理员 PowerShell 进入 `C:\ProgramData\NiratanPaddleOCR`，执行 `.\tools\uv.exe sync --frozen --offline --cache-dir 'C:\Users\codexssh\niratan-paddle-ocr\uv-cache' --link-mode copy`，测试通过后执行该目录的 `service.cmd install`。不要再次从准备目录复制或删除模型；准备目录安装器会拒绝覆盖已存在的正式目录。

Niratan 的「外部窗口 OCR」与「OCR 图片对比」可设置共享、持久保存的 PaddleOCR 服务地址，默认为 `http://127.0.0.1:19086`。填写 HTTP(S) 主机地址与端口即可，例如 `https://itx.example.com`；客户端自动请求 `/recognize`，地址不接受账号密码、额外路径、查询参数或 fragment。截图会发送到用户填写的服务器，客户端拒绝所有 HTTP 重定向，不会自动启动服务。

脚本默认监听回环；将脚本部署到 ITX 并保留默认监听时，可在 Mac 上使用 SSH 隧道访问它（将 `user@itx` 替换为实际 SSH 用户和主机）：

```sh
ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:19087:127.0.0.1:19086 user@itx
```

然后在 Niratan 填写 `http://127.0.0.1:19087`。使用其他 HTTP(S) 地址时，须自行部署兼容该 HTTP 契约的服务或反向代理；直接访问指定监听接口需按上节配置 `--host` 与网络访问策略；客户端地址配置本身不包含远程安装、连接或模型下载。

## HTTP 契约

默认使用模型原生最小分辨率。仅第一次输出已到 EOS、非空、没有定位结构标记且解析为 `malformed_spotting` 时，才以 358400 最小目标重试一次。若预处理画布面积低于模型原生最小像素且最长边不超过 896，且第二次仍为完整非空纯文本无定位，则第三次在画布四周增加半个最长边（至少 8 像素）的白边，为贴边小字提供定位背景；内容尺寸不变，输出框扣除累计白边后还原。正常结果、空结果、截断、部分定位或退化框均不触发重试。每次取整后的实际像素先检查当前设备上限（CUDA 1605632，MPS/CPU 409600），通过后才移入 GPU；高分辨率重试超限则直接失败，不重复生成原生结果。不使用重复惩罚或截断规则修改正常重复文字。

高度超过宽度两倍的窄竖图先按需等比缩小（最长边不超过 896），再居中补白到约 1:2 画布，以避免紧裁竖排导致退化定位框。普通图不额外处理；模型输出的框会扣除留白并映射回原始请求图，裁剪到原图边界。零面积框或完全位于留白区的框仍被拒绝。`rawText` 保留的是模型对画布的归一化定位 token，不能直接按原图尺寸解码；客户端应使用已还原的 `blocks`。

`GET /health`：`provider`、`mode=spotting`、`modelRevision`、实际 `device`、`cold`。HTTP 开始监听时预热已完成，device 为实际设备，cold 为 false。

`POST /recognize`，`Content-Type: application/json`：

```json
{"image":"BASE64_PNG", "rightToLeft":true}
```

返回原图 width、height，blocks 中每个元素含 `box: [x,y,width,height]`、`text`、`isVertical`，以及 metadata（modelRevision、device、dtype、mode、inferenceSeconds、maxPixels、attention、inputTransform、processedSize）和 rawText。坐标是原图左上原点像素，不是模型缩放处理图；processedSize 显式返回模型输入的宽高。inputTransform 签名 `native-high-context-retry-device-budget-v7` 必须纳入比较报告／缓存键。文字区域采用四角坐标的轴对齐包围框；竖排由框形状估计。服务保持模型输出顺序，Niratan 使用统一的阅读顺序处理；rightToLeft 由请求携带供共同接口使用。生成失败、非空文字缺失定位 token 或未到 EOS 不会当作空识别成功。完整 EOS 空输出表示模型未检出，不证明图片无字。

图片上限 20 MiB、40 MP，HTTP JSON body 上限 28 MiB，返回上限 4 MiB。无 CORS，拒绝带 Origin 的 POST，默认只监听回环。单线程最多一个推理任务；客户端应顺序请求，并设置至少 150 秒超时。最多三次推理共享 2048 个生成 token、120 秒预算（Transformers 的 max_time 在当前生成步结束后检查，不是进程级硬中断）；复杂整页可能被截断而返回 502。CUDA 大图比原 409600 预算耗时更长，且模型仍可能漏字或识错；单张回归通过不代表所有漫画准确。`attemptCount` 记录返回结果来自第几次尝试，`inferenceSeconds` 涵盖整个识别流程；仅最终失败才保存失败样本。

健康查询在推理时排队。`400` 请求无效，`502` 生成内容无效或不完整，`503` 模型不可用。HTTP 错误不返回内部路径或异常细节。

`service-runtime.log` 记录请求状态、输入尺寸、块数和耗时。模型输出被拒绝时另记固定原因码、画布与处理尺寸、生成 token 数及 EOS 状态；不记录图片、原始模型文本或识别正文。异常消息不会原样写入 HTTP 错误日志。

服务目录的 `config.json` 用 `{"captureFailures": true}` 控制失败样本保存；设置为 `false` 立即关闭，无需重启，设置可跨重启保留。未配置、格式错误或值不是布尔值时默认关闭。仅模型输出校验失败时保存 `failure-captures/case-*`，包含请求裁图 `input.png`、原始解码输出 `raw.txt` 和诊断 `metadata.json`。最多 50 份，每份图片不超过 20 MiB、文本不超过 4 MiB；达到上限后停止保存，不覆盖已有样本。将旧 `case-*` 目录移入 `failure-captures/archive/<时间戳>/` 可保留样本并释放采集名额，归档子目录不计入上限。健康接口的 `failureCaptureEnabled` 表示当前是否仍可采集。样本可能包含私人内容，仅在明确需要排查时启用，排查完成后清理临时文件。

新样本目录继承 `failure-captures` 的 ACL。允许 SSH 诊断账户只读查看现有及后续样本，可在管理员终端执行 `icacls "C:\ProgramData\NiratanPaddleOCR\failure-captures" /grant "ISHIKO-ITX\codexssh:(OI)(CI)RX" /T`；这不会授予写权限。

## 验证

```sh
/Volumes/code/.niratan-ocr/paddle-vl-1.6/.venv/bin/python -m unittest -v
```

测试涵盖官方封装格式和兼容的文本＋八坐标格式、原图比例、竖排、空结果、残缺／越界／退化框、图片校验。性能与实际 MPS 验证记录见 `VERIFICATION.md`。

官方来源：

- https://huggingface.co/PaddlePaddle/PaddleOCR-VL-1.6 （Transformers v5、spotting 预处理规范）
- https://github.com/PaddlePaddle/PaddleX/blob/develop/paddlex/inference/pipelines/paddleocr_vl/uilts.py （定位 token 使用 0–1000 归一化坐标）

Windows 支持上述命令行启停与开机任务；尚未加入模型下载界面或服务管理 UI。
