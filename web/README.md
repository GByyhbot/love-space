# Web 前端

在 web 目录使用 Node.js 24 运行以下命令。

```sh
npm ci
npm test
npm run build
```

构建先用 vue-tsc 检查类型，再由 Vite 生成 static/shell.js。FastAPI 直接提供该文件，线上无需另启动 Node。修改源码后一起提交构建产物。发布静态资源时同步更新 static/index.html 中的版本参数和 static/sw.js 中的缓存版本。回滚时还原匹配的源码与产物，使用新的缓存版本避免设备复用旧文件。

## 页面与交互

- routes.ts 管理哈希路由和标题，navigation.ts 管理滚动位置与导航有效期。异步响应写入状态、转场或恢复滚动前检查 current()。
- main.ts 的 connect 管理登录界面与主导航。所有业务路由由 Vue 挂载到 #page，src/pages/index.ts 分派一级页面和「我们」工具页。路由变化后卸载旧视图，同一路由按组件和列表键更新。
- 新页面在 src/pages 中定义组件和数据类型，在 loaders.ts 接入数据。保留原有深链、表单标识和事件委托，补齐前进后退、快速切页和退出清理测试。

- 聊天、音乐、报备等业务脚本通过页面模型提供数据和行为。现有 JavaScript 渲染函数与 TypeScript、Vue 单文件组件一起构建。旧版富文本、记录卡片等片段经 pages/ui.ts 的 markup 接入，传入前必须转义动态内容。新文本直接使用 Vue 文本绑定。
- 地图和聊天记录列表的子节点由各自的渲染器维护。请勿在 Vue 已挂载子组件的容器上写入 innerHTML。切换账号时重置导航状态，清理未完成的异步任务。

## 浏览器回归

在仓库根目录按 .github/workflows/ci.yml 的 Web 任务启动本地 FastAPI 和 Chromium。每组测试使用独立的临时 DATA_DIR，关闭 RUN_WORKER，并把 E2E_ORIGIN 指向本地服务。测试会创建账号和修改数据，请勿指向生产环境。

依次运行 tests/e2e 下的 smoke.py、parity_392.py、vue_shell.py 和 business_views.py，分别验证基本交互、双账号业务、Vue 页面切换和各路由的布局、重复刷新与异步交互。截图位于 test-results/views。

### 电脑双浏览器播放测试

使用本机已安装的 Chrome、Edge 和 FFmpeg。以下命令在仓库根目录运行，使用临时数据目录和无声测试片。watch_fixture 只在本地测试进程内模拟 Capy 上游，浏览器通过应用的鉴权、视频流和 Range 接口读取 MP4。

```powershell
$env:WATCH_TEST_CLIP = Join-Path $env:TEMP 'love-watch-test.mp4'
ffmpeg -y -f lavfi -i testsrc2=size=320x180:rate=24 -t 18 -c:v libx264 -pix_fmt yuv420p -movflags +faststart $env:WATCH_TEST_CLIP
$env:DATA_DIR = (New-Item -ItemType Directory (Join-Path $env:TEMP ([Guid]::NewGuid().ToString()))).FullName
$env:RUN_WORKER = 'false'
python -m uvicorn watch_fixture:app --app-dir tests/e2e --host 127.0.0.1 --port 18945
```

另开终端运行下列命令。每次测试使用空数据目录。测试结束后关闭本地测试服务。

```powershell
$env:WATCH_TEST_CLIP = Join-Path $env:TEMP 'love-watch-test.mp4'
$env:E2E_ORIGIN = 'http://127.0.0.1:18945'
python tests/e2e/watch_playback.py
```

截图位于 test-results/watch-desktop。测试覆盖双账号选片、倍速对齐、快速暂停、片源列表、取流、跳转和播放失败重试。外部服务的实际可达性需要单独检查。
