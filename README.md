# 极核智行 JiheDrive · iOS 16.7 适配版

上游是 chenyulong1130/jihe-drive-ios（最低 iOS 17），本仓库把部署目标降到 iOS 16.7，可在 iOS 16.7.2 上安装。

- 部署目标：iOS 16.7（project.yml）
- iOS 17 专属 API 已收敛到 JiheDrive/Core/Design/iOS16Compat.swift 与 JiheDriveWidget/WidgetCompat16.swift
- 构建：macOS 上 ./build-ipa.sh，或 Actions 手动触发 Build unsigned IPA

产物为未签名 ipa，用 Sideloadly 自签安装（免费证书 7 天）。
