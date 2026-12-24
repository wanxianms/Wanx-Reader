## 本次修复
- 哔哩轻小说发现页报错 org is not defined：补 org.jsoup.Jsoup.parse 兼容层。
- 蓝批小说发现页报错 reading 'get'：补 java/cache 等全局桥接与 Packages Java 包兼容。
- 七猫官方发现页分类点击没反应：支持 text/select/button 分类与 action 执行（搜索、筛选、登录、刷新）。
- 起点中文月票榜显示没有书籍：ruleExplore 为空时回退 ruleSearch，修复默认规则链；空结果提示带解析原因。
- 大批书源无结果：补 XPath、java.getString/getElements、md5Encode、t2s/s2t、timeFormat 等常用 API。
- 更新弹窗显示具体修复内容。
