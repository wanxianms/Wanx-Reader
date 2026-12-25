## 本次修复

- 番茄发现等请求偶发 TLS 握手被中断时自动重试 3 次（退避），补齐 Accept/Accept-Language/Connection 请求头，连接超时放宽，错误提示改为网络连接失败请重试。
