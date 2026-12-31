# 阅读主链路冻结

小说、漫画、音频、视频的生产阅读主链路已冻结。冻结边界覆盖主应用入口、生成路由、会话编排、数据源适配和
三个独立阅读/播放 package 的生产源码与 package 清单；测试、文档和冻结检查本身不在冻结范围内。

| 内容 | 主链路边界 |
| --- | --- |
| 小说、漫画 | `lib/features/reader`、主应用 `app_router.dart`/`app_startup.dart`、`mg_read_reader_ui/lib` |
| 音频 | `lib/features/media`、主应用 `app_router.dart`/`app_startup.dart`、`mg_read_audio_player/lib` |
| 视频 | `lib/features/media`、主应用 `app_router.dart`/`app_startup.dart`、`mg_read_video_player/lib` |

冻结意味着：不得修改、格式化、重构、替换依赖、调整公开 API、改变路由接线或新增生产文件。当前工作区中已
存在的阅读器 OHOS 与 OHOS 媒体 release/arm64 变体也已纳入本地快照；它们只额外允许干净提交态，不能再出现
第三种状态。每次 Flutter 检查都会执行 `tools/check_reading_mainline_freeze.ps1`，并在 CI 中单独校验同一份
SHA-256 基线。

如确需改变主链路，必须先得到用户明确的解冻授权；解冻变更应单独说明影响范围、重新验证四条链路，并在同一
变更中更新 `reading-mainline-freeze.json`，不得以修改基线来掩盖未经授权的源码变化。

本次经用户授权的定向调整涉及鸿蒙电视遥控入口、AVPlayer 超分辨率控制和播放器内音量手势。小说、漫画和音频生产链路保持原有实现。设备不支持增强时保留普通播放。

本次 EPUB 定向解冻允许小说数据适配、公开插图模型、分页和滚动显示调整。
宿主继续拥有资源读取与解码准备，阅读器消费图片尺寸和提供者，使用小说语义位置保存插图位置。
漫画、音频和视频生产链路保持原有实现。固定版式沿用现有支持范围。

本次经用户授权同步上游 `6d597556` 至 `1e132505` 的累计更新，涉及小说、漫画、音频、视频及路由。
保留 OHOS 原生媒体、ArkWeb、系统窗口、文件与网络桥接；重新记录生产源码校验值。

本次经用户授权定向解冻视频 package，同步上游 `1e132505` 至 `0d8ba29e` 的视频交互、
续播和焦点修复，保留鸿蒙原生播放、超分、音量与系统栏适配。小说、漫画和音频链路保持冻结。
验证完成后重新记录视频生产源码校验值。

经用户授权，本次仅调整小说、漫画、音频、视频加载页及视频播放页的系统栏样式。鸿蒙端让页面背景延伸到
透明系统栏，保留原有显隐、方向及会话行为。仅更新 `reader_entry_transition.dart`、`media_entry_cover.dart`
和 `video_player_stage.dart` 的校验值。

经用户授权，模拟器复验后的定向解冻仅涉及小说工具栏的状态栏底色、漫画系统栏图标明暗和音视频加载页
在系统栏处的背景衔接。对应校验值仅更新 `text_reader_chrome_widgets.dart`、`comic_reader_view.dart`
和 `media_entry_cover.dart`。阅读与播放逻辑保持冻结。

本次经用户授权同步上游 `b7c8dd8d` 的累计阅读与播放更新，定向调整小说、漫画、音频和视频生产边界。
保留鸿蒙原生媒体与窗口桥接、透明系统栏及工具栏底色衔接。更新清单以记录实际同步后的源码，
后续仍按冻结规则校验。

本次定向恢复上游音视频加载页和音频迷你播放器的视觉样式，保留鸿蒙全视口渐变、安全区和系统栏适配。
仅更新 `media_entry_cover.dart` 和 `source_audio_playback_host.dart` 的校验值。

本次经用户授权的上游同步与验证修复，定向解冻本地 EPUB 阅读适配，补充插图解码与内部链接跳转。更新 content_library_local_reader.dart 和 text_reader_content_widgets.dart 的校验值，横向分页同步渲染插图。其他阅读链路继续受冻结检查保护。

横向分页正文绑定已分页的链接范围，复用纵向正文的宿主链接处理。仅更新
`text_reader_content_widgets.dart` 的校验值，链接目标仍由宿主解析。

本地 EPUB 插图通过图像描述符读取尺寸，避免预加载章节时提前解码首帧。
描述符和缓冲区在读取后释放，显示时继续使用 Flutter 图片解码与缓存。

本次恢复本地 EPUB 插图的百分比宽度解析与显示，保留图像描述符的释放逻辑。仅更新本地阅读适配的校验值。
