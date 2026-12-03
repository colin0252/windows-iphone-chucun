# iPhoneDrive

按 `2026.12/思路` 做的 iOS App：把 Windows 电脑的 WebDAV 目录当成 iPhone 的远程硬盘，并支持相册自动备份。GitHub Actions 自动打未签名 IPA。

## 功能

- 服务器配置：地址、端口、账号、密码；可保存多台服务器
- 文件浏览：目录列表、进入、返回、下拉刷新
- 文件操作：上传（多选）、下载、新建文件夹、重命名、删除
- 传输列表：上传进度、下载完成后可直接分享/存储
- 相册备份：一键把照片/视频上传到电脑，自动跳过已备份项
- 文件 App 集成：通过 File Provider 扩展把服务器挂到系统「文件」App（需要签名工具正确签 `.appex`）

## 构建

1. 新建 GitHub 仓库，把本目录全部文件上传（保持目录结构）。
2. 进入 Actions → `Build iPhoneDrive IPA` → Run workflow。
3. 构建完成后下载 artifact `iPhoneDrive-IPA`，里面是 `iPhoneDrive-unsigned.ipa`。
4. 用全能签等工具签名安装。

本地构建需要 macOS + Xcode 16 + XcodeGen：
