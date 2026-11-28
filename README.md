# 自研虚拟摄像头（替换四海 VCam）— 操作手册

## 一、为什么这条路走得通，而"打补丁"走不通

四海包里的 `vcam3.8.7.dylib` 不是四海写的，是 **VCam 官方的 SDK**（内部标识 `xin.hujao.vcam`），
四海只在外面套了一层自己的卡密界面（`四海` / `请输入卡密` / `向授权服务器验证当前卡密`）。

真正拦住我们的东西叫 **lease**：

```
VCamLicenseManager.currentLease   →  返回 24 字节 C++ 结构体（不是对象，走 x8/sret）
媒体层拿着这个结构体才肯起播，拿不到就 15 秒超时
```

这个结构体是**服务器签发**的。本地能改的是「要不要检查」，改不出「检查通过后的凭据」。
所以前面 42 处布尔补丁只能骗过 UI，一开播就露馅 —— 这是架构决定的，不是补丁数量不够。

**换成我们自己的 dylib，就不存在这个问题：没有lease、没有卡密、没有服务器。**

---

## 二、技术路线一句话

```
不动主二进制。四海已经在 Aweme 里写了一条加载指令：

    @executable_path/Frameworks/VCamLocalVideoV2_13_stream_base.dylib   ← 41.2.0 真版包
    @executable_path/Frameworks/vcam3.8.7.dylib                          ← 36.5.0 老包

我们就把这个文件换成自己的 dylib，同名同路径。
加载指令、条目数、签名结构全部不变 —— 等于"整体替换掉注入的逻辑"。
包里的 DYYY（抖音增强插件，拦强制升级）原样保留。
```

我们的 dylib 干的事：

```
钩 -[AVCaptureVideoDataOutput setSampleBufferDelegate:queue:]
  └→ 把 delegate 换成 NSProxy
       └→ 拦 captureOutput:didOutputSampleBuffer:fromConnection:
            └→ 原地改写这一帧的像素内容（尺寸/格式/时间戳全不动）
                 └→ 下游预览、编码器、推流 SDK 拿到的还是它认识的那个 buffer
```

**这个思路有硬证据**：四海的 `vcam3.8.7.dylib` 里同时含有 `setSampleBufferDelegate:queue:`
和 `captureOutput:didOutputSampleBuffer:fromConnection:` 两个选择器 —— 它用的就是这条路。
抖音直播真正的采集在 `VolcEngineRTC.framework`（火山直播 SDK）里，不在主二进制。

---

## 三、这一版修掉的三个致命缺陷

上一版源码看着完整，实际跑起来一帧都改不了。三处都是真问题：

### ① 只认 BGRA，而摄像头给的是 NV12

```
火山 SDK 给 AVCaptureVideoDataOutput 设的格式是 '420f'
（kCVPixelFormatType_420YpCbCr8BiPlanarFullRange，NV12 双平面）
旧代码走进 "unsupported pixel format" 分支 → 直接 return → 画面纹丝不动
```
现在 `VCPixelWriter` 支持 BGRA / 420f / 420v，NV12 走「BGRA 中转 → 2×2 采样转 YUV」，
BT.709 整数换算，全范围/视频范围都对。

### ② proxy 没人持有，回调时是野指针

`setSampleBufferDelegate:queue:` 的 delegate 是 **weak 语义**。旧代码 `alloc` 完传进去就不管了，
局部变量一出作用域就释放。现在用关联对象挂在 output 上，生命周期跟着 output 走。

### ③ 取帧时间用错了

`currentItemTime` 在刚起播时常是无效值，导致 `hasNewPixelBufferForItemTime:` 永远返回 NO。
改成 `itemTimeForHostTime:CACurrentMediaTime()`。

顺带把「拉流」换成「读本地文件」——不依赖电脑、不依赖 WiFi、不会被网络抖动搞崩。

---

## 四、你要做的事（三步）

### 第 1 步：云编译出 dylib（约 3 分钟，一次性）

> 这台 Windows 没有 iOS 工具链，编译必须在 macOS 上做。GitHub 免费提供，你不用装任何东西。

1. 打开 https://github.com ，登录
2. 右上角 `+` → `New repository` → 名字随便（比如 `vcam`）→ 选 **Public** → 勾 `Add a README file` → `Create repository`
3. `Add file` → `Upload files` → 把这个文件夹**整个拖进去**（必须包含 `.github` 目录）→ `Commit changes`
4. 点上方 `Actions` → 左边选「编译 VCAM dylib（无需 Theos）」→ `Run workflow` → 绿色按钮
5. 等 1~2 分钟刷新，点进这次运行 → 页面底部 `Artifacts` → 下载 `libVCAM` → 解压得到 **`libVCAM.dylib`**

### 第 2 步：把 dylib 交给我，我出包

dylib 到手后直接发我。我做的：
- 校验架构（必须 thin arm64）、校验里面没有四海残留
- 替换 `Frameworks/VCamLocalVideoV2_13_stream_base.dylib`（41.2.0 包）或 `Frameworks/vcam3.8.7.dylib`（36.5.0 包）
- 在 Info.plist 打开「文件」App 访问（`UIFileSharingEnabled`）
- 产出 `抖音G1_自研VCam_41.2.0.ipa`

工具已经写好：`C:\re\vcam\make_g1.py`，也可以自己跑：
```
python make_g1.py --dylib libVCAM.dylib
```
底包默认是 `抖音41.2.0_VCam3.8.26待签名.ipa`（真版本 41.2.0 / 412021），
换 36.5.0 老包用 `--base` + `--target` 指定。

### 第 3 步：全能签签装

导入 IPA → 选证书 → 签名 → 安装。**证书那张带红字「证书撤销」的照样能签**（签得出、装得上，
只是以后会掉签要重签）。登录照旧走「找回账号 → 原设备扫码」。

---

## 五、换片不用重签（关键）

包里已经把「文件」App 访问打开了，所以：

```
手机「文件」App → 浏览 → 我的 iPhone → 抖音 → vcam/ → 把新视频拖进来
```

插件启动时按文件名排序取**第一个**视频，读到头自动重开实现无缝循环。
只有一个视频时不用写任何配置。

要精确指定文件名，就在 `我的 iPhone/抖音/` 下放一个 `vcam_config.plist`：

| 键 | 值 | 说明 |
|---|---|---|
| `enabled` | true / false | 总开关 |
| `mode` | `file` / `hls` / `pattern` | 不写=自动（有本地片就 file） |
| `file` | `myvideo.mp4` | 指定素材目录里的某个文件 |
| `fit` | `fill` / `fit` | fill=裁剪铺满（默认），fit=留黑边 |
| `fallback` | `pattern` / `camera` | 取不到帧时：画彩条 / 保留真实摄像头 |
| `stream_url` | `http://电脑IP:8080/live.m3u8` | 只有 mode=hls 才用 |

---

## 六、分阶段验证（别跳步）

### 阶段 1：确认 hook 命中

配置 `mode = pattern`，进抖音**开播预览**（不是刷视频，刷视频不走摄像头）。

- 看到彩条 + 移动方块 + `VCAM POC frame=N` → Hook 成功
- 还是真实画面 → 看 syslog 有没有 `[VCAM] tweaked loaded` / `[VCAM] wrapped sampleBufferDelegate`

### 阶段 2：确认能读到文件

配置 `mode = file`，放一个视频进 `Documents/vcam/`。预览画面应该变成那个视频。

### 阶段 3：实推验证

另一台手机进直播间看画面。

---

## 七、还没做的（说清楚，别当它已经有了）

| 项 | 状态 | 说明 |
|---|---|---|
| **声音** | ❌ 没做 | 现在只换画面，音轨还是手机麦克风收音。短剧要配音得做音频层：钩 `AVCaptureAudioDataOutput` 的同名 delegate，灌视频音轨。这是下一块独立工作。 |
| **帧率** | 1:1 跟随 | 每个摄像头回调消费一帧。源是 25fps、摄像头 30fps 时会快约 20%；素材先转成 30fps 即可。 |
| **竖屏素材** | 需先摆正 | 变换矩阵按显示尺寸算，素材本身要是正的。 |
| **抖音风控** | 平台规则 | 虚拟推流/录播挂机属平台判定范畴，账号风险自行权衡，与插件实现无关。 |

---

## 八、文件清单

| 文件 | 作用 |
|---|---|
| `VCAMHook.m` | Hook 入口 + 装钩，delegate 用关联对象保活 |
| `VCDelegateProxy.m` | NSProxy 只拦帧回调，其余原样转发 |
| `VCPixelWriter.h/.m` | ★核心：往 BGRA / NV12 里写画面（BT.709 换算） |
| `VCStreamSource.h/.m` | 本地文件逐帧解码循环 / HLS 拉流取帧 |
| `VCFrameSource.h/.m` | 彩条测试图（阶段 1 验证、取不到帧时兜底） |
| `VCConfig.h/.m` | 读配置、找素材目录 |
| `build_dylib.sh` | clang 直接编译，不用 Theos |
| `.github/workflows/build.yml` | 云编译 |
| `vcam_config.plist` | 配置模板 |
| `Tweak.xm` / `Makefile` / `control` / `VCAMTest.plist` | 旧 Theos 方案，已废弃 |
| `电脑端推流/` | 只有走 HLS 模式才需要，本地文件模式用不上 |
