# Wanx Reader

## 📖 介绍

**Wanx Reader** 是一款安卓阅读器，基于开源项目 [Anx Reader](https://github.com/Anxcye/anx-reader) 开发，并参考 [Legado with MD3](https://github.com/HapeLee/legado-with-MD3) 的书源功能，加入了 Legado 小说书源支持。

导入书源后可以找书、发现、看目录，并把整本下载为 EPUB 入书架，继续使用原有的阅读、笔记、AI、统计与 WebDAV 同步功能。

---

## ✨ 特性

* **小说书源：** 导入 Legado 书源 JSON（仅小说源），支持找书搜索与发现页。
* **JS 规则：** 支持书源的 @js 规则、jsLib、登录筛选设置，兼容字体解密类书源。
* **下载入书架：** 整本抓取生成 EPUB 入书架，章节缓存，失败可重试。
* **固定签名：** 每个版本签名一致，可直接覆盖安装升级。
* **自动更新：** 通过 GitHub Releases 检查更新，更新公告只弹一次。

---

## 🛠️ 核心功能

1. **多格式支持：** EPUB、FB2、MOBI、AZW3、TXT、PDF 本地阅读。
2. **书源找书：** 自定义书源搜索、发现、详情、目录、正文抓取。
3. **阅读体验：** 字体、背景、行距、翻页模式、TTS 朗读、翻译。
4. **笔记与 AI：** 高亮笔记导出 Markdown、AI 助手、阅读统计。
5. **同步：** WebDAV 备份与多设备同步。
6. **完全开源：** 无广告，仅 Android。

---

## 📥 下载

最新版本在 [GitHub Releases](https://github.com/wanxianms/Wanx-Reader/releases) 下载 APK（arm64-v8a）。

包名：`com.wanx.reader`

---

## ❤️ 致谢

* [Anxcye/anx-reader](https://github.com/Anxcye/anx-reader)：阅读器本体与基础功能。
* [HapeLee/legado-with-MD3](https://github.com/HapeLee/legado-with-MD3)：书源功能参考。
* [gedoor/legado](https://github.com/gedoor/legado)：书源格式的源头。

---

## ⚠️ 免责声明

本软件不内置任何第三方书源与内容。书源由用户自行导入，其来源、合法性与使用后果由用户自行判断并承担责任。请遵守所在地法律法规与相关网站的服务协议，不得用于侵犯知识产权等违法违规行为。

## 📄 许可证

[MIT](LICENSE)
