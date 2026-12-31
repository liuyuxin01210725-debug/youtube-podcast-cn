<!-- 声间本项目 Standing 指针：只约束本 App 真机人工矩阵，不改跨产品共用规则，不另开 L0。 -->

「可听」以装机后的真机人工矩阵为准，包括人耳实听和手点。详情见 `attention/装机宣称可听前必跑.md`。听后感读取失败时锁写并保留原字节。单集音轨或修订损坏只隔离该集。

官方签包只走本安全工程的 `make shengjian-sign-iphoneos OUTPUT=<隔离目录>`。要求干净树（含非 ignored 未跟踪文件）、已推送的安全分支 tip、真实源 SHA、构建墙钟戳和产物 hash 校验。路径、参数或门禁不满足即停止。禁止改用直接 xcodebuild 或旧脚本、传 `-allowProvisioningUpdates`、下载 profile 或向源码写版本戳。`branch@SHA` 绑定源版本，`BUILD_TIMESTAMP` 记录本次构建墙钟（Asia/Shanghai，禁止使用 Git AuthorDate）。签包成功只留隔离产物与记录。

真实官方安装成功且校验通过后，才调用 `shengjian_current_promote.py` 原子提升 CURRENT，依据实际安装和校验记录，禁止手填成功标记。未装、安装失败或校验失败时保留原 CURRENT。隔离或 mock 干跑仅验证门禁。2026-11-22 用户明确本轮只检查和准备，手机和 live CURRENT 保持原样，覆盖安装由本人另行授权。

Mac 普通发布的音频预检纠正及目录事务验收边界见 [Mac 发布音频预检纠正](t624-mac-publish-preflight.md)。

Edge 渲染的请求身份、计数口径及校准边界见 [Edge 渲染证据](t625-edge-render-evidence.md)。

普通发布的逐段完整性闸与核收边界见 [普通发布逐段完整性](t627-segment-integrity.md)。

本批（t631）已点选积压合格成片可先经官方增量入口导入、不等待逐集试听，听后反馈；未听仍记未听，不改「可听」与质量 PASS 定义。见 [t631 本批先导入后听反馈](t631-import-without-per-episode-listen.md)。

外部 Gemini 网页译稿的文件接收、按批次记录界面显示模型及后续复核边界见 [t633 Gemini 网页译稿接收](t633-gemini-app-manual-import.md)。

Gemini 优先方向、DeepSeek 回退、禁止自动切换与失败自动重发，以及同一 job 按段接续的规则见 [t636 翻译供应方偏好](t636-translation-provider-preference.md)。

逐段说话人确认与短音听核凭证规则见 [t644 逐段说话人确认凭证](t644-segment-review-evidence.md)。

## 新节目与滑动回归（2026-12-31）

- 新节目发布前轻量核对译稿 `t_start/t_end` 单调有效，确认没有重复推送大文件。此项为流程核对，不增设拒发规则。
- 运行 `make test-scroll-regress`。独立方案逐项验证 P1 的 16 项和 AR1–AR7，缺项、失败、跳过或无法读取测试结果均阻断。模拟器结果一律标注「待真机冒烟」。
- 真机签包必须走 `scripts/shengjian_sign_iphoneos.py` 或 `make shengjian-sign-iphoneos`。签包前自动运行滑动门禁，提升 CURRENT 和宣称可听时只认官方 `build-record.json`，核对 `scroll_gate.passed == true`、同一完整源码 SHA、包路径和四探针实测证据。
- 手动直接运行 `xcodebuild` 能绕过签包脚本，仓库无法技术拦截。此类包不得提升或宣称可听。现有 CURRENT 摘要文件不能代替上述构建记录核对。
