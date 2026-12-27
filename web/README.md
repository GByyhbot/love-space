# Web 前端

在 web 目录使用 Node.js 24 运行以下命令。

```sh
npm ci
npm test
npm run build
```

构建先用 vue-tsc 检查类型，再由 Vite 生成 static/shell.js。FastAPI 直接提供该文件，线上无需另启动 Node。修改源码后一起提交构建产物。发布静态资源时同步更新 static/index.html 中的版本参数和 static/sw.js 中的缓存版本。回滚时还原匹配的源码与产物，使用新的缓存版本避免设备复用旧文件。

## 页面迁移

- routes.ts 管理哈希路由和标题，navigation.ts 管理滚动位置与导航有效期。异步响应写入状态、转场或恢复滚动前检查 current()。
- main.ts 的 connect 管理登录界面与主导航。page 接管账号资料和通知，其他页面先卸载 Vue 组件，再交给 static/app.js 渲染。每次只让一个渲染器管理 #page。
- 新页面在 src 中定义组件和数据类型，在 loaders.ts 接入数据，再由 page 分派。保留原有深链、表单标识和事件委托，补齐前进后退、快速切页和退出清理测试。

## 浏览器回归

在仓库根目录按 .github/workflows/ci.yml 的 Web 任务启动本地 FastAPI 和 Chromium。每组测试使用独立的临时 DATA_DIR，关闭 RUN_WORKER，并把 E2E_ORIGIN 指向本地服务。测试会创建账号和修改数据，请勿指向生产环境。

依次运行 tests/e2e 下的 smoke.py、parity_392.py 和 vue_shell.py，分别验证基本交互、双账号业务和 Vue 页面切换。
