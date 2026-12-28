# 总经理驾驶舱控制中心

这是斐讯主架仓的本地管理工作台。服务端使用 Python 3.11 标准库，前端使用原生 HTML、CSS 和 JavaScript，不需要额外依赖。

## 启动

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File 'J:\斐讯\总经理驾驶舱\control\start-hub.ps1' -Background
powershell -NoProfile -ExecutionPolicy Bypass -File 'J:\斐讯\总经理驾驶舱\control\start-hub.ps1' -Status
powershell -NoProfile -ExecutionPolicy Bypass -File 'J:\斐讯\总经理驾驶舱\control\start-hub.ps1' -Stop
```

默认页面地址是 `http://127.0.0.1:18800`。服务只绑定本机回环地址。

## GitHub 项目工作台

页面中的“GitHub 项目”标签调用 `/api/github/projects`，通过本机 GitHub CLI 的只读命令获取最多 100 个仓库，并展示仓库状态、私有属性、默认分支、分支列表、最近 5 条提交和更新时间。

先确认 GitHub CLI 已登录。工作台不会保存或输出令牌，也不会执行创建、推送、合并、删除和权限变更。

```powershell
gh auth status
```

接口也可直接检查。

```powershell
Invoke-RestMethod 'http://127.0.0.1:18800/api/github/projects' | ConvertTo-Json -Depth 8
```

## 自测

```powershell
py -3 -I -B 'J:\斐讯\总经理驾驶舱\control\tests\test_hub.py'
node --check 'J:\斐讯\总经理驾驶舱\control\ui\app.js'
```

测试使用随机端口并在结束时关闭 HTTP 服务。真实的 Magpie 切换、签名、NAS 写入和 GitHub 写操作不在自动测试范围内。
