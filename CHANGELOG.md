<!-- 约定：每版发版时同步更新 assets/CHANGELOG.md，在顶部新增 ## 版本号 段（- 列表写具体内容），否则应用内更新内容页找不到该版本只会显示默认文案；根目录本文件用于 GitHub Release 说明。 -->
## 本次修复

- 番茄发现等请求偶发 TLS 握手被中断时自动重试 3 次（退避），补齐 Accept/Accept-Language/Connection 请求头，连接超时放宽，错误提示改为网络连接失败请重试。
