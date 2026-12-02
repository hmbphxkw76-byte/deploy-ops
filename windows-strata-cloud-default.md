# Strata 桌面版默认走云端 API 模型（Windows）

> 适用：Windows 上的 Strata 桌面版（本地推理 + 云模型混合）。目标：**新聊天默认使用已配置的云 API 模型**（本文以 NVIDIA 的 `moonshotai/kimi-k3.1-pro` 为例），并规避两个会让界面卡在「正在连接本地引擎…」的启动问题。手册与配套脚本 [`scripts/strata-cloud-default.mjs`](scripts/strata-cloud-default.mjs) 配套使用，重复执行安全。
>
> 已通过版本：Strata **0.2.23**（入口包 `index-BY_zgtrw.js`，2026-12-02 实测）。

## 0. 参数区

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `STRATA_HOME` | `%LOCALAPPDATA%\Programs\Strata` | 安装目录（含 `strata-desktop.exe`、`host\`、`node\`） |
| `STRATA_DATA` | `%USERPROFILE%\.strata` | 数据目录（会话、提供商、设置） |
| `PROVIDER_FILE` | `%STRATA_DATA%\data\model-providers.json` | 云服务商配置（含 API 密钥，明文存放） |
| `CONNECTION_ID` | 取 `model-providers.json` 第一条 | 云连接 id |
| `MODEL_ID` | `moonshotai/kimi-k3.1-pro`（不存在则取该连接第一个模型） | 默认云模型 |
| `PORT` | `8791`（可被 `STRATA_PORT` 覆盖） | 本机 host 端口，以窗口地址 / `/api/health` 为准 |

执行前向用户确认 `CONNECTION_ID` / `MODEL_ID`（其余保持默认即可）。

## 1. 背景：为什么必须改前端包

- Strata 的聊天模型是**按会话记住**的：会话的 `preferences.remoteModel` 有值就走云 API（`runRemoteTurn`），为 `null` 则走本机引擎。产品**没有**全局默认模型开关，也**没有**「优先云、失败降级本机」的路由；旧的全局选择键 `strata.remote-model.v1` 早已废弃。
- 因此「永远默认云模型」只能落在前端构建产物上：把初始选择与「会话未记录选择」时的回退改为云模型。用户显式切到本机（存下 `remoteModel:null`）后仍保持本地，语义不变。
- 安装目录里的前端是压缩后的构建产物，**Strata 每次自动更新都会覆盖**；本文的补丁需要可在更新后快速重打（第 7 章）。

## 2. 前置检查

```powershell
# 1) 安装与进程
Get-Process strata-desktop -ErrorAction SilentlyContinue        # 桌面壳
Get-CimInstance Win32_Process -Filter "Name='node.exe'" |
  Where-Object { $_.CommandLine -match 'host\\server\\index.mjs' }   # Node host

# 2) 版本与入口包
Get-Content "$env:LOCALAPPDATA\Programs\Strata\host\package.json" | Select-String '"version"'
Get-ChildItem "$env:LOCALAPPDATA\Programs\Strata\host\dist\assets\index-*.js"

# 3) 云提供商是否已配置（应能看到连接与模型；密钥不外泄、不打印）
Test-Path "$env:USERPROFILE\.strata\data\model-providers.json"

# 4) Node（用于跑补丁脚本；系统没有就用 Strata 自带的）
node --version
# 备用解释器：& "$env:LOCALAPPDATA\Programs\Strata\node\node.exe" --version
```

前置条件：Strata 已安装并能启动；设置 → 模型里已添加云提供商（含 API 密钥）。**补丁必须先完全退出 Strata 后再打**（运行中进程会占用文件、且重启前改动不生效）。

## 3. 幂等执行步骤

### 3.0 安装 Strata 与云提供商（新机首次）

1. 用官方安装包安装 Strata（本机为 0.2.23，装到默认目录 `%LOCALAPPDATA%\Programs\Strata`；安装程序同时带上自带 Node 24 与 Python Control，无需另配环境）。
2. 启动一次：进入 **设置 → 模型**，添加云提供商（OpenAI 兼容协议），填入 `baseUrl`、API 密钥与模型列表（本例 NVIDIA：`https://integrate.api.nvidia.com/v1`，模型含 `moonshotai/kimi-k3.1-pro`）。设置写完即落盘到 `%USERPROFILE%\.strata\data\model-providers.json`。
3. 完全退出 Strata，再执行下面的补丁。

### 3.1 一键打补丁（推荐）

```powershell
# 在仓库根目录（deploy-ops）执行；先预演，再正式执行
node scripts/strata-cloud-default.mjs --dry-run
node scripts/strata-cloud-default.mjs

# 换机 / 自定义路径时
node scripts/strata-cloud-default.mjs --home "D:\Apps\Strata" --connection-id "<连接 id>" --model-id "<模型 id>"
```

脚本对以下各处做**精确特征串**替换（每处仅允许命中一次，否则报错退出），首次修改前为每个文件留一份 `<文件>.strata-cloud-default.bak`：

| # | 文件 | 改动 | 目的 |
| --- | --- | --- | --- |
| 1 | `host/dist/assets/index-*.js`（入口包，取最大者） | 初始 state `providers:null,remoteModel:null,` → `remoteModel:{connectionId,modelId}` | 冷启动即为云模型 |
| 2 | 同上 | 会话切换回退 `…?.preferences?.remoteModel??null` → 「preferences 含 `remoteModel` 键则用它，否则用默认云模型」 | 新会话继承云模型；用户显式切本地（存了 `null`）不受影响 |
| 3 | 同上 | 引导超时 `{timeoutMs:8e3,…}` → `{timeoutMs:3e4,…}` | 冷启动硬件探测较慢时不至于引导失败 |
| 4 | `host/server/hardware.mjs` | `detect()` 增加并发去重（共享同一次探测），缓存 TTL `30_000` → `300_000` | 避免多个引导请求各自跑一遍 `nvidia-smi`/CIM 形成「探测风暴」，拖垮启动 |
| 5 | `host/server/index.mjs` | 静态资源 `.js` 的 `cache-control` → `no-cache`（`index.html` 仍 `no-store`，图片/字体不变） | 防止入口包被浏览器缓存出旧副本，和懒加载 chunk 拼成两份 bundle |
| 6 | `host/dist/index.html` | 若脚本标签带 `?v=…` 查询串则去掉 | 与 chunk 内的 `./index-*.js` 导入统一为同一 URL（见第 6 章踩坑 1） |

> 手工改动的等价源码位置（便于版本更新后重新定位）：前端逻辑在 `src/lib/store.ts`（初始 state、`set()` 内会话切换回退、`bootstrapTiming`）；服务端为 `host/server/hardware.mjs` 的 `detect()` 与 `host/server/index.mjs` 的 `staticFile()`。

### 3.2 生效

完全退出 Strata（托盘图标 → 退出；或结束 `strata-desktop.exe`），再从开始菜单/桌面启动。仅重载页面也可生效（JS 已 `no-cache`）。

## 4. 验证部署

```powershell
# 1) 语法
node --check "$env:LOCALAPPDATA\Programs\Strata\host\dist\assets\index-BY_zgtrw.js"
node --check "$env:LOCALAPPDATA\Programs\Strata\host\server\hardware.mjs"
node --check "$env:LOCALAPPDATA\Programs\Strata\host\server\index.mjs"

# 2) host 健康（端口以实际为准）
curl.exe -s http://127.0.0.1:47831/api/health
```

界面验证（打开 `http://127.0.0.1:<端口>` 于浏览器，或直接在 Strata 窗口操作）：

1. **单实例**：DevTools → Network/Performance 里 `index-*.js` 只出现**一个 URL**（历史踩坑：出现带查询串和不带查询串两份即失败，见第 6 章）。
2. **无横幅**：顶部没有「正在连接本地引擎…」黄色条；等待约 15s 不复发。
3. **模型徽标**：聊天输入框旁的模型按钮显示 `moonshotai/kimi-k3.1-pro`。
4. **设置 → 模型**：能看到提供商卡片（如「NVIDIA · 5 模型 · API 密钥已保存」）。
5. **行为**：新建聊天默认云模型；在老会话里手动切到本机模型后，重启应用仍是本机（显式选择被记住）。

任一项不符 → 先跑 `node scripts/strata-cloud-default.mjs --dry-run` 看是否有「找不到定位串」，再按第 7 章处理。

## 5. 换一台 Windows 电脑：迁移清单

新机准备：安装**同版本** Strata（或更新到目标版本后按第 7 章重打补丁）→ 完全退出 → 拷贝数据 → 打补丁 → 启动。

需要拷贝的（`%USERPROFILE%\` 下）：

| 路径 | 内容 | 备注 |
| --- | --- | --- |
| `.strata\data\model-providers.json` | 云连接与 API 密钥 | **含明文密钥**：仅本地传输，权限收紧，勿入库/外发 |
| `.strata\data\chats\` | 会话历史与索引 | 可选，按需 |
| `.strata\data\state.json` | 设置、偏好、setup 状态 | 可选；不同版本间结构可能变化，异常时先删再让应用重建 |
| `.strata\data\uploads\`、`.strata\data\agent\` | 附件与 agent 配置 | 可选 |

补丁文件本身（`.strata-cloud-default.bak`）**不用拷**——在新机上对新安装重新打即可。API 密钥不要写进本仓库任何文件。

## 6. 踩坑速查（两次真实故障的根因）

1. **界面卡在「正在连接本地引擎…」骨架屏，但接口都正常**
   根因：入口 HTML 用了带 `?v=…` 的脚本 URL，而懒加载 chunk 硬编码 `import "./index-*.js"`（无查询串）→ 浏览器按两个 URL 各加载一份 bundle → **两个 store 实例**，渲染用的那份停在初始态。表现为「内部已连上、界面像没连上」，且时好时坏。
   解法：统一 URL（脚本第 6 项）+ `.js` 全程 `no-cache`（第 5 项）。验证用「单实例」检查。
2. **冷启动偶发连不上 / 设置页空白**
   根因：启动引导并发请求 `/api/engine` 等接口，每个请求都触发一次硬件探测（Windows 下 `nvidia-smi` + 两次 PowerShell CIM，单次约 5s，5 并发各 8s+），超过原 8s 引导超时。
   解法：`hardware.mjs` 并发去重 + TTL 5min；前端引导超时 30s。

## 7. 版本更新后如何重打

Strata 自动更新会替换 `host\dist` 与 `host\server`，补丁失效（回到本机默认，或重现卡启动）。处理顺序：

1. 更新后先完全退出并重新启动一次，确认新版本号：`host/package.json` 的 `version`。
2. 直接跑 `node scripts/strata-cloud-default.mjs`：
   - 全部「已是补丁后状态 / 已写入」→ 完成；
   - 出现「找不到定位串」→ 压缩产物变了，进入第 3 步。
3. 从 sourcemap 重新提取特征串：构建产物自带 `.map`（`sourcesContent` 含全部 TS 源码），在仓库执行：

```powershell
node -e "const fs=require('fs');const m=JSON.parse(fs.readFileSync(process.argv[1],'utf8'));const i=m.sources.findIndex(s=>/store\.ts$/.test(s));console.log(m.sourcesContent[i].length)" "$env:LOCALAPPDATA\Programs\Strata\host\dist\assets\index-<新哈希>.js.map"
```

   对照第 3.1 节的源码位置，在源码里确认语义未变，再把 `scripts/strata-cloud-default.mjs` 中对应的 `from/to` 字符串更新为新压缩串（压缩变量名可能整体变化，建议以语义片段+唯一性为准），并用 `--dry-run` 验证后正式执行。
4. 更新本文件头部的「已通过版本」与入口包名。

## 8. 还原

```powershell
node scripts/strata-cloud-default.mjs --restore     # 用 .bak 还原全部补丁文件
# 早期手工备份后缀为 .strata-default-remote.bak，--restore 同样识别
```

还原后完全退出 Strata 再启动。还原只影响补丁文件，不动 `.strata` 数据与密钥。

## 9. Agent 注意事项

- **先检查再执行**：先 `--dry-run` 与前置检查，已打过补丁的机器直接跳过，不重复写。
- **打补丁前必须完全退出 Strata**；执行后提示用户重启，不擅自结束用户正在运行的会话进程。
- **失败即停**：脚本报「找不到定位串」时不要猜测性改写，按第 7 章提取特征或交还人工确认。
- **密钥纪律**：`model-providers.json` 含明文 API 密钥——不打印、不粘贴到文档/日志/仓库；迁移传输后提醒用户删除中间副本。
- **危险操作先确认**：结束进程、删除 `.strata` 数据、跨机拷贝含密钥文件前逐项征求同意。
