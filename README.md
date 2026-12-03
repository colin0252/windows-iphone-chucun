# windows-iphone-chucun（iPhoneDrive）

把 Windows 电脑的 WebDAV 目录当成 iPhone 的远程硬盘，并支持相册自动备份。GitHub Actions 自动打未签名 IPA。

## 构建
1. 把 9 个文件按路径提交到仓库。
2. Actions → `Build iPhoneDrive IPA` → Run workflow。
3. 下载 artifact `iPhoneDrive-IPA` 里的 `iPhoneDrive-unsigned.ipa`，用全能签等工具签名安装。

## Windows 端（rclone 提供 WebDAV）
```powershell
rclone serve webdav "X:\Files" --addr :8080 --user iphone --pass Iphone2026
New-NetFirewallRule -DisplayName "WebDAV 8080" -Direction Inbound -LocalPort 8080 -Protocol TCP -Action Allow -Profile Private
```
App 里地址填 `http://电脑IP:8080`（热点通常 `192.168.137.1`）。

## 注意
- File Provider 扩展需要主 App 和 `.appex` 都正确签名并带同一 App Group；未签名 IPA 用第三方工具重签时，若漏签 `.appex` 或没 App Group，扩展会加载失败。App 内文件浏览、上传下载、相册备份不受影响。
- 局域网 http 访问已在 Info.plist 加 `NSAllowsLocalNetworking`。
