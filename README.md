# 取证截图

把 Excel 里的网页链接批量转成带地址和截图的 Word 文档。应用支持关键词定位、原位截图、失败重跑、截图预览和断点续跑。

![取证截图主界面与预览，使用合成示例数据](Assets/Workspace.png)

## 下载和使用

在 [GitHub Releases](https://github.com/Starlight-bananice/evidence-screenshot/releases/latest) 下载适用于 Apple 芯片的 macOS 压缩包。需要 macOS 14 或更新版本。

1. 解压后，将「取证截图」拖到「应用程序」，再打开。Excel 和 Word 处理组件已经随应用打包。
2. 导入 `.xlsx`。表头需要包含平台、作者、标题和链接，也识别「来源网站」「原文作者」「标题/微博内容」「原文/评论链接」等常见列名。
3. 按需填写关键词。输入 `芯片/研发` 会查找任一词。输入 `芯片+研发` 会尝试让两组词在同一张截图里出现。
4. 点「截图未完成」。从左侧筛选或勾选条目，可以重跑、移除和预览。最后点「导出 Word」。

首次打开时，macOS 可能提示无法验证开发者。这一版没有 Apple 公证。确认下载来源后，可参考 [Apple 的打开方式](https://support.apple.com/zh-cn/102445)。

## 浏览器与截图

内置浏览器可以直接使用。若要复用日常 Chrome 的登录状态，需要在对应 Chrome 配置里安装并启用 OpenCLI Browser Bridge，并在本机安装 [OpenCLI](https://github.com/jackwener/opencli) 命令。工具栏的「浏览器」可切换两种模式。

- 关键词已经在标题或正文的可见区域时，保留当前画面。关键词未命中、图片页和视频页会采用当前可见区域。
- 自动截图包含实际网址与网页区域，会遮挡已识别的网站导航账号信息。
- 移除链接仅影响任务列表及 Word 导出，可恢复；Excel 原表仍可正常使用。
- 成功截图及任务状态会保存在本机。再次导入同一位置的 Excel 可继续。

## 从源码构建

需要 macOS 14 或更新版本、Xcode Command Line Tools 和与你的 Mac 架构匹配的 Python 3.13。构建出的应用包含 Excel / Word 运行组件，使用者无需另装 Python。

```sh
python3.13 -m venv .venv
.venv/bin/python -m pip install -r requirements-build.txt
EVIDENCE_BUILD_PYTHON="$PWD/.venv/bin/python" ./build.sh "$PWD/取证截图.app"
```

构建脚本会按 Python 进程的架构生成应用。构建 Intel 版本时，应使用 x86_64 Python 和对应的依赖轮子。第三方许可随应用位于 `Contents/Resources/ThirdPartyNotices`。
