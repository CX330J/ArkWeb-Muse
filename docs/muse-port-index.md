# Muse 逐提交移植索引

Muse `fb5f496` 最近 30 条，89 条文件记录，57 个路径。目标 origin/main：ChatGPT `a1f2a2f` · Gemini `765e815` · Omni `a1b821c`。

基准、状态码、适配文件和验收步骤见 [执行规格](muse-port-spec.md)。

## 产品最近 30 条（不含本地提交）

运行 `python -B tools/muse_port_matrix.py --recent --index` 查看产品快照的三仓状态。

- M（6）：`53a0386`、`6ca2100`、`ac98924`、`20ef458`、`f81270d`、`b43b64c`
- P0（11）：`825ff49`、`9842291`、`d9b2e87`、`f36cd95`、`07364d7`、`4538751`、`037ad18`、`3964509`、`6810dfc`、`572133b`、`87c2174`
- P1（9）：`fb5f496`、`e95bdb1`、`5a187d1`、`50d1fee`、`8fd5987`、`423e67e`、`46a9b69`、`04372cf`、`6ebe456`
- P2（1）：`ea7df52`
- T（2）：`5df4bb6`、`11ad59a`
- X（1）：`c67a751`

## 历史 279 条（含原五条 T0，最终版 `88d7da5`）

|Muse|优先级|ChatGPT|Gemini|Omni|主题|
|---|---|---|---|---|---|
|269ff81|X|X|X|X|docs: queue notification integration and track resumed work|
|371d07b|X|X|X|X|docs: record resumed optimization and notification scope|
|9819ae4|X|X|X|X|docs: record Gemini and Omni verification baseline|
|fb92303|X|X|X|X|docs: record verified Gemini fixture delivery|
|dea8b9d|X|X|X|X|docs: record standby mode regression and parallel repair scope|
|4458d50|X|X|X|X|docs: align notification flow with cloud Muse direct push|
|776d8b2|X|X|X|X|docs: record completed regressions and build dependency investigation|
|619d112|N|ADXZ|ADRXZ|ADRXZ|feat(notifications): add persistent local chat notification choice|
|26306af|X|X|X|X|docs: record verified source deliveries and direct push contract|
|f02423a|X|X|X|X|feat(push): add direct Huawei sender for Muse cloud tasks|
|840329f|N|ADXZ|ADRXZ|ADRXZ|feat(notifications): bind direct cloud push and merge account routing|
|3ae84fb|X|X|X|X|docs: record direct push delivery and device validation status|
|d84a59e|P2|ARXZ|ADXZ|ARXZ|fix(web): restore offscreen media observers after BFCache|
|22af4b0|N|AX|AX|AX|fix(notifications): reject stale background reply work|
|dbd2dd2|P2|DSX|ADX|DX|fix: keep stale fingerprint edits from closing current sheets|
|1c71cb2|N|AXZ|AXZ|AXZ|fix: serialize and invalidate personal push clipboard copies|
|f116a6f|N|XZ|XZ|XZ|fix: reserve push configuration copies before settings complete|
|6637ce7|X|X|X|X|build: package the direct Huawei cloud sender separately|
|5e2c791|X|X|X|X|docs: record verified direct push delivery and pending integration|
|29f38fe|P2|ARX|ADX|ARX|perf(web): batch media protection checks and preserve active playback|
|c4068ad|P1|SX|SX|SX|build(proxy): support reproducible x86_64 emulator core diagnostics|
|3ae90f3|P1|DX|DX|DX|fix(proxy): preserve nested YAML flows and invalidate stale parsed caches|
|6a72f1b|P2|ADX|ADRX|ADRX|fix(muse): harden profile rename lifecycle|
|7b3f911|X|X|X|X|docs: record settings lifecycle delivery|
|14905fc|P0|ADSX|ADSX|ADSX|fix(native): synchronize mihomo listener lifecycle|
|daaaee6|P2|ADX|ADX|ADX|perf: use shared ArkWeb renderer on phones|
|8d54269|X|X|X|X|docs: clarify direct Huawei push delivery path|
|1b4faea|P2|ADXZ|ARXZ|ARXZ|fix(muse): retain BFCache pressure restore across lifecycle|
|ce6434d|T|AX|AX|AX|test(muse): fix node explorer row access|
|a08c74c|P2|ADRX|ADRX|ARX|perf(muse): tighten traffic resume and theme observer|
|b7c2d04|X|X|X|X|docs(muse): record emulator rss stability sample|
|d45cf78|X|X|X|X|docs(muse): record push startup audit|
|0273025|P2|ARX|ADX|ARX|perf(muse): cache nav mutation probes|
|27d3039|N|ADXZ|ADXZ|ADXZ|fix(muse): bound notification routing inputs|
|2cc4b1f|X|X|X|X|docs(muse): record push configuration delivery|
|3c5259d|X|X|X|X|docs: record direct push configuration verification|
|5012f89|X|X|X|X|docs: hand off Dec 20-21 Muse notification work|
|3769b79|X|X|X|X|docs: clean up handoff metadata formatting|
|967f4e0|X|X|X|X|docs: record handoff verification|
|7ed52cc|X|X|X|X|Add device-scoped ArkWeb notification gateway|
|04b50ac|P1|D|D|D|fix(subscription): parse block-scalar node names and tags|
|e7ec73c|P1|D|D|D|fix(proxy): apply automatic mode before network startup|
|27f59ed|X|X|X|X|build(muse): prepare debug N+1 version 2000081|
|f25489f|P1|D|D|D|fix(proxy): start handoff reserves promptly|
|9e19b72|P1|AD|AD|AD|fix(proxy): fast-path settled bearer startup|
|fc3afcf|P0|AD|AD|AD|fix(proxy): share cold boot verification deadline|
|e0bf2b6|P1|AD|AD|AD|perf(proxy): shorten verified node switches|
|bea1d56|T|A|A|A|test(proxy): complete screening lifecycle stubs|
|7188b7c|T|D|D|D|test(proxy): align failed switch rollback coverage|
|a11e61a|P2|AD|D|AD|fix(muse-ui): keep hub detent stable during dismiss|
|f360d05|P1|AD|D|AD|fix(muse-ui): stabilize node list updates while scrolling|
|b69870b|P1|AD|D|AD|fix(muse-ui): prevent tab and panel crossfade bleed|
|6471916|P2|ABD|D|AD|fix(muse-ui): refresh safe area and position transition toast|
|fa88a35|P2|AD|D|AD|fix(muse-ui): render score weights on the tap frame|
|5456ad7|M|-|-|-|合并复核|
|7d6c40a|N|ADXZ|ADRXZ|ADRXZ|feat(muse): unify push kit notification gateway|
|498d101|MC|D|D|D|合并复核|
|a53eba0|N|AD|AD|AD|refactor(muse): remove legacy sdk token notification UI|
|a7c10e8|P2|AD|ADR|DR|refactor(muse): remove sdk token storage and status wiring|
|eb09eb5|T|A|A|A|test(muse): align notification panel coverage|
|4c45f88|P1|AD|AD|AD|perf(muse): reuse pool signature during config build|
|b155a56|M|-|-|-|合并复核|
|6cd5ae0|X|X|X|X|feat(push-worker): scaffold Cloudflare D1 gateway|
|e73cd2e|X|X|X|X|feat(push-worker): add encrypted D1 notification store|
|83849d0|X|X|X|X|feat(push-worker): add Huawei Push Kit WebCrypto transport|
|e303ba8|X|X|X|X|feat(push-worker): add Streamable HTTP MCP facade|
|adaec80|X|X|X|X|feat(push-worker): implement REST notification gateway|
|5f2de0d|X|X|X|X|test(push-worker): cover D1 REST Huawei and MCP flows|
|3cf73ed|X|X|X|X|fix(push-worker): accept showPreview preference alias|
|dff7abe|X|X|X|X|docs(push-worker): add Cloudflare deployment guide|
|eccae34|M|-|-|-|合并复核|
|8b6b20e|P2|AD|D|AD|fix(muse-ui): return undefined detentSelection during dismiss to eliminate rebound|
|8c77b3c|N|A|A|A|fix(muse-ui): match CloudPushPanel run() and reload() arity after SDK strip|
|478c8b9|X|X|X|X|chore(muse-push): wire live Cloudflare Workers gateway [endpoint]|
|a69cd19|N|ADZ|ADZ|ADZ|refactor(muse-ui): remove Huawei account push authorization row|
|8946644|N|AD|AR|AR|perf(muse-push): simplify cloud notification pairing|
|b4684d4|N|ADZ|ADRZ|ADRZ|feat(muse-push): add local notification history|
|7c079b9|N|AD|AR|AR|perf(muse-push): reuse webview for deep links|
|243cbf1|N|ADX|ADX|DRX|feat(muse-push): align prompt and worker limits|
|996a4c1|N|A|A|A|fix(muse-push): lazy load notification history|
|27739f1|X|X|X|X|chore(muse): bump versionCode 2000085 for ArkMuse|
|53dbcc0|P2|AZ|AZ|AZ|perf(web): retire Turbopack side receiver interception|
|aa78072|P2|ADR|ADR|ADR|perf(web): align Muse scrolling with sync ArkWeb rendering|
|6a3a335|P2|AR|AR|AR|perf(web): remove subresource UI-thread interception|
|eec9792|P2|ADR|ADR|ADR|perf(web): narrow nav raster shield and fingerprint hot paths|
|4091f1e|MC|D|R|R|合并复核|
|794c124|N|ADZ|ADRZ|ADRZ|feat(muse): simplify cloud push settings card|
|83111e7|MC|D|R|R|合并复核|
|27e0e79|P2|AD|D|AD|fix(muse): smooth control hub sheet resize and dismiss|
|875cdc8|P2|D|D|D|perf(muse): avoid empty display sync frame callbacks|
|48e8009|M|-|-|-|合并复核|
|0706310|P1|ADR|ADR|ADR|perf(muse): optimize observers native egress and async probes|
|94dfc95|P2|AD|AD|AD|Wire AbilityStage memory trim forwarding|
|5440d9e|P1|ADR|ADR|ADR|Cache startup scripts and gate optional cold work|
|56c0fc7|P1|D|R|R|Use shared proxy preload gate for saved routes|
|0046336|P2|AD|AD|AD|perf(muse): offload large profile vault JSON|
|1a37ece|P2|ADR|ADR|ADR|perf(muse): trim shell interaction hot paths|
|81a9fe5|P2|AD|AD|AD|fix(muse): keep profile JSON fallback inline-safe|
|ad74cf7|P1|AD|AD|AD|fix(muse-ui): retain stable node explorer identities|
|75ab4a7|P1|AD|ADR|ADR|perf(muse-proxy): split chained config startup timing|
|60619c7|P1|AD|AD|AD|perf(subscription): reuse all-enabled pool merge|
|a31735a|N|ARZ|ADZ|ARZ|perf(web): remove retired side notification receiver|
|fbb1c59|N|AX|AX|AX|test(web): document notification payload audit and preserve offline probe|
|4d662ac|P2|AD|D|D|fix(web): skip site isolation in single renderer|
|720de1f|X|X|X|X|chore(release): bump debug versionCode to 2000085 (n+1)|
|5d1e68c|P1|ADR|ADR|ADR|Fix Muse 120Hz touch boost and node list scrollbars|
|fc10a9b|N|A|A|AR|fix(push): retain forced token registration requests|
|cde9276|P1|AD|ADR|ADR|fix(subscription): revert rejected pool toggles|
|c711263|P0|AD|AD|AD|fix(web): require advanced security for proxy ingress|
|89cdb18|P0|AD|AD|AD|fix(security): abort unfinished HUKS sessions|
|fb86a60|T|D|D|D|test(web): mark advanced security ready in handoff fixture|
|e498dc3|P0|D|D|D|fix(native): harden direct DNS filtering and handoff|
|09fef41|P0|AD|AD|AD|fix(native): harden Muse NAPI lifecycle and DNS paths|
|6cd4496|M|-|-|-|合并复核|
|514eefc|P1|AD|ADR|ADR|perf(proxy): cut cold-start probes and decouple filter saves (P0)|
|3528d5a|MC|D|R|R|合并复核|
|2abf9ad|T|A|A|AD|test(muse): bind cloud-push warmup helpers in coordinator harnesses|
|08fe074|T|AD|AD|AD|test(web): pin the coalesced WebHost touch frame booster contract|
|20ce64e|T|AD|D|AD|test(muse-ui): follow undefined hub detent and endpoint node identity|
|9dec0e4|T|AD|AD|AD|test(web): model advanced-security readiness in egress gate harnesses|
|7127b48|T|A|A|A|test(muse-ui): accept synchronous score-weight disclosure and opaque reveals|
|2c75a30|T|D|D|D|test(muse-ui): pin the lifted system toast offset and page visibility|
|ec9b4e5|T|D|D|D|test(proxy): allow the cloud-push warmup stop ahead of the hide scan cancel|
|54c8ba1|T|A|A|A|test(web): follow download scripts into the cached document-start set|
|2220b54|T|A|A|A|test(muse): follow live-host deep-link reuse and the shared touch booster|
|d43ae52|T|A|A|A|test(web): pin the nav probe cache baseline to its pre-cache revision|
|5c2e949|M|-|-|-|合并复核|
|52abe09|P1|AD|AD|AD|fix(chain): keep transit block-scalar payloads opaque to sanitizer|
|16a876c|M|-|-|-|合并复核|
|7bc6547|P1|SX|SX|SX|fix(mihomo): sync hardened arm64 libmihomo_core.so with sync StopEmbedServer and PUT /configs|
|9bfaa18|P2|AD|AD|AD|fix(web): resolve the download dialog on system Back|
|7a944d8|P2|ADR|AD|AD|fix(web): dismiss the context menu popup after an action|
|309aaf7|MC|D|D|D|合并复核|
|da34303|P0|ADR|ADR|ADR|fix(security): fail closed on account-switch wipe and unhardened cold start|
|8b3773b|M|-|-|-|合并复核|
|ba66901|P2|ADR|ADR|ADR|fix Muse WebView OOM recovery and JS timeout|
|de5d4c7|N|AD|AD|AD|fix push deep-link skill matching|
|b85e432|N|A|A|AR|fix proactive cloud push token synchronization|
|51de4c3|M|-|-|-|合并复核|
|b4e5500|P1|AD|AD|AD|fix(ui): defer hub mount and chunk node rebuilds|
|64d9faa|M|-|-|-|合并复核|
|6dde1b4|P1|AD|AD|AD|fix(subscription): back off failed auto refresh|
|a043e23|M|-|-|-|合并复核|
|ab8b7cc|P2|AD|AD|AD|fix: respect tablet hub safe-area insets|
|107f047|M|-|-|-|合并复核|
|e9bdc8a|P0|D|D|D|fix(native): bound direct uplink black-hole waits|
|95a7ee5|P0|AD|AD|AD|fix(native): drain egress streams before idle cuts|
|33b4740|M|-|-|-|合并复核|
|435d7e2|P1|AD|AD|AD|fix(proxy): filter placeholders and configure DNS|
|50e4f0c|M|-|-|-|合并复核|
|7c50124|P0|AD|AD|AD|fix(muse): fail closed on vault read errors|
|5fd4286|P2|AD|AD|AD|fix(muse): rollback failed durable preferences|
|3c1b34e|M|-|-|-|合并复核|
|ecc05c1|P2|AD|AD|AD|fix(startup): recover corrupt and blank launches|
|ac47417|M|-|-|-|合并复核|
|ae5cfac|P2|ADR|AD|AD|fix(web): repair download bridge and date virtualization|
|05c7dc8|MC|A|A|A|合并复核|
|1c5541d|T|A|A|A|test(ui): model deferred control hub mount|
|a03caaf|T|D|A|A|test(ui): account for deferred node-list placeholder|
|026b775|MC|A|A|A|合并复核|
|36fe8ef|X|X|X|X|Optimize push worker pairing D1 round trips|
|da6f3db|X|X|X|X|Fairly rate limit pairing claims|
|2e9ef19|X|X|X|X|Surface invalid Huawei push tokens|
|1408174|M|-|-|-|合并复核|
|ab8a683|P1|AD|AD|AD|fix: persist subscriptions before cache cleanup|
|85b7bb5|P1|AD|AD|AD|fix: retain cache on info-only subscription refresh|
|67bb75b|M|-|-|-|合并复核|
|fe8de4b|P1|AD|AD|AD|perf(muse): keep proxy node list reference-stable|
|af75190|M|-|-|-|合并复核|
|faa9f62|N|A|A|A|fix(muse): prefetch cloud push pairing prompt|
|7e7464b|T|A|A|A|test(mihomo): track embedded controller restart API|
|5f4dc6d|MC|A|A|A|合并复核|
|3dee983|P2|AR|AR|AR|fix: fall back when web sheet back fails|
|e380c35|P2|AR|AR|AR|fix: detect ignored web sheet back dismissal|
|2371de0|M|-|-|-|合并复核|
|4b2df93|P2|AR|AD|AD|Guard Muse OAuth popup handler cleanup|
|022faa0|M|-|-|-|合并复核|
|edc5050|P2|AR|AR|AR|fix(web): avoid orphan Muse popup controller|
|129bf5d|M|-|-|-|合并复核|
|b0623f0|N|A|A|AR|fix(muse): pair cloud push with current token|
|660544f|M|-|-|-|合并复核|
|9710d10|P2|AD|AD|AD|fix(muse): avoid pre-mutating hub state on swipe dismiss|
|b0a7959|M|-|-|-|合并复核|
|85f2bda|P2|AD|AD|AD|perf(muse): remove capsule tap gesture arbitration delay|
|60f77bf|M|-|-|-|合并复核|
|68d503f|P2|AR|AR|AR|perf(web): keep Muse gesture focus immediate|
|a9b590e|M|-|-|-|合并复核|
|222ba1f|P2|AD|AD|AD|perf(ui): avoid redundant control hub state writes|
|043822f|M|-|-|-|合并复核|
|751df4f|P0|AD|AD|AD|fix(subscription): fail closed on native parser rejection|
|a17d546|P0|AD|AD|AD|fix(proxy): reject unsafe subscription nodes and rules|
|186dd50|P1|AD|AD|AD|fix(subscription): harden protocol fallback and redirects|
|a2f682d|M|-|-|-|合并复核|
|862ca56|P0|AD|AD|AD|fix(muse): harden chained proxy YAML safety|
|71ec158|M|-|-|-|合并复核|
|9e73acd|P1|ADR|ADR|ADR|Add gated background WebView timer pause|
|5e10818|P1|ADR|ADR|ADR|Guard download picker hops from timer pause|
|3c80344|MC|DR|DR|DR|合并复核|
|b884a88|P0|AD|AD|AD|fix Muse proxy handoff recovery and probe latency|
|ba384e7|M|-|-|-|合并复核|
|4047837|P1|AD|AR|AR|perf(muse): unblock direct wifi cold start|
|50fb0f8|M|-|-|-|合并复核|
|04b6692|P1|ABDRX|ABDRX|ABDRX|feat(muse): Wave 1A push routing/limits/scope, keyboard RESIZE_VISUAL, cellular fastpath & UI cleanup|
|790734d|P2|ADR|ADR|ADR|perf(muse): isolate Web attribute chain from volatile load state|
|624840f|N|AX|AX|AX|feat(push): suppress notifications during foreground and local presence|
|ad77cc3|N|AD|AR|AR|feat(push): wire notify presence leases into app lifecycle|
|9ddadde|P0|AD|ADR|ADR|fix(proxy): guard active config ownership and cancel stale subscription IO|
|bbd0530|X|X|X|X|fix(push): recover stale sending leases and bound notify dispatch retries|
|c474ded|X|X|X|X|fix(push): reserve Huawei token bytes in notification_size|
|5ae1cb2|N|A|A|AR|fix(push): keep local reply fallback when cloud status is unknown|
|3bdc679|X|X|X|X|fix(push-worker): retry transient provider failures with backoff|
|a762902|X|X|X|X|docs(push): document outbox lease recovery|
|d79397b|X|X|X|X|fix(push-worker): treat response body read failures as transient|
|5aa7573|X|X|X|X|test(push-worker): cover scheduled outbox expiry and attempt cleanup|
|8767cac|X|X|X|X|fix(push-worker): respect claim lease before failing exhausted rows|
|ba0d8fc|X|X|X|X|fix(push-worker): keep in-flight rows out of expiry cleanup|
|6b989d7|X|X|X|X|fix(push): guard outbox lease reclaim and finish by attempt|
|88b3d91|N|A|A|AR|fix(push): fail open when stored binding read fails|
|e509284|X|X|X|X|test(push): cover token-size bug window and pre-enqueue rejection|
|6632efa|X|X|X|X|fix(push-worker): harden retry concurrency and classification|
|2763b73|X|X|X|X|test(push-worker): exercise claim-lease guards during expiry cleanup|
|2311528|N|AX|AX|ARX|fix(push-worker): reject oversized notifications pre-enqueue|
|a196a92|N|A|A|AR|fix(push): make account-switch presence park nonblocking|
|90f2737|P1|AD|AD|AD|fix(proxy): widen remembered-route proof timeout and keep wall bar|
|7ec3502|P1|AD|AD|AD|fix(ui): clear emulator ArkUI state/sheet warnings and region pill clipping|
|8b1c8a6|P1|AD|AD|AD|fix(proxy): guarantee unique LazyForEach keys for node explorer rows|
|40e32c4|P0|AD|AB|AD|fix(proxy): guard listener probe socket ownership|
|2647cdc|P1|AD|AD|AD|fix(proxy): reserve remote fallback slots in lean pools|
|62343b5|P0|AD|AD|AD|fix(proxy): reject multi-hop dialer proxy cycles|
|93e4a17|P1|AD|AD|AD|feat(proxy): persist anonymous diagnostic failure stages|
|48f3770|P1|AD|AD|AD|fix(proxy): expire purity samples and align ranking confidence|
|aa2bfe6|P1|AD|AD|AD|fix(proxy): classify subscription failures and fence refresh handoffs|
|4577d4d|P1|AD|AD|AD|fix(proxy): reuse validated filter pipeline for never-empty fallback|
|bb6baad|P1|AD|AD|AD|fix(proxy): align protocol gate normalization with parser|
|3d99863|M|-|-|-|合并复核|
|843da8a|P0|ADR|ADR|ADR|fix(web): harden native egress watchdog, IME nav lock and gate-reopen recovery|
|e5eda88|M|-|-|-|合并复核|
|2af01d1|P1|AD|AD|AD|feat(proxy): bounded default-network validation wait|
|644002e|P0|AD|AD|AD|fix(proxy): truthful handoff deadline, non-poisoning stop barrier|
|cc9f285|P1|ABD|ABD|AD|fix(proxy): non-destructive cache restore and network-scoped probe progress|
|8fcd02f|P1|AD|AD|AD|fix(config): all-junk fallback and YAML block-scalar safety|
|d0676a7|P0|AD|AD|AD|fix(gate): empty-key fail-closed, override reapply and handoff deadline|
|69c1364|M|-|-|-|合并复核|
|19507a7|P1|AD|AD|AD|fix(filter): classify unsupported proxy types as REASON_PROTOCOL while staying fail-closed|
|87c2174|P0|AD|ADR|ADR|fix(proxy): close A4 coordinator/UI orchestration gaps|
|b43b64c|M|-|-|-|合并复核|
|572133b|P0|AD|AD|AD|fix(proxy): A2 core engine — 6 P0 fixes for cellular handoff, standby & screening|
|f81270d|M|-|-|-|合并复核|
|6ebe456|P1|AD|AD|AD|fix(config): constrain subscription junk group matching|
|04372cf|P1|AD|ADR|ADR|fix(lifecycle): consume Ability background duration on foreground|
|ea7df52|P2|AD|AR|AR|fix(subscription): disclose deferred auto-refresh pool apply|
|46a9b69|P1|AD|AD|AD|fix(ui): match complete node identities and clear empty filters|
|423e67e|P1|ABD|ABD|ABD|fix(subscription): keep refresh state honest and reimport pasted entries|
|8fd5987|P1|D|D|D|fix(arkts): add explicit withTimeout generics in MihomoCore and align ScreeningPipeline default concurrency test|
|6810dfc|P0|AD|AD|AD|fix(proxy): Wave B1 edge fixes and cross-bearer validation wiring|
|20ef458|M|-|-|-|合并复核|
|9842291|P0|ADR|ADR|ADR|fix(gate): close Wave C2 egress, coordinator, IME and retained-reload P1/P2 findings|
|3964509|P0|AD|AD|AD|fix(proxy): close canceled probe rounds and preserve deadline truth|
|037ad18|P0|AD|AD|AD|fix(proxy): scope validated probe history to the current network|
|4538751|P0|AD|AD|AD|fix(proxy): reserve an executable chained fallback URL window|
|07364d7|P0|AD|AD|AD|fix(proxy): cancel and clean orphaned standby kernel starts safely|
|f36cd95|P0|AD|AD|AD|fix(proxy): cap startup waits for the native stop barrier|
|d9b2e87|P0|AD|AD|AD|fix(proxy): record wall expiry on repeated deadline finish|
|ac98924|M|-|-|-|合并复核|
|11ad59a|T|A|A|A|test(proxy): align wave7-a2 assertions with wave C1 fallback reserve and ProxyRecoveryPolicy delegation|
|5df4bb6|T|D|D|D|test(proxy): verify cross-network Wi-Fi sample restores as warm hint without polluting live cellular delays|
|825ff49|P0|D|D|D|fix(proxy): prevent fail() evaluation spin and enforce native one-shot direct-route handoff deadline|
|c67a751|X|X|X|X|docs: enforce latest origin/main check before build and install|
|50d1fee|P1|D|D|D|Tighten network handoff fast path and retain cache hints|
|e95bdb1|P1|D|D|D|fix(proxy): preserve tested delays across bearer switches and tighten handoff fast path to <=2s|
|6ca2100|M|-|-|-|合并复核|
|5a187d1|P1|AD|AR|AR|Preserve node delay badges during network handoff|
|53a0386|M|-|-|-|合并复核|
|fb5f496|P1|AD|AR|AR|fix(proxy): keep confirmed-dead delay=0 entries and align wave7-a2 <=2s constants|
|a680f42|T0|A|A|A|test(proxy): cover both standby pool views and 1600ms stop barrier cap|
|377f581|T0|D|D|D|test(handoff): exercise current retry, paired probes, config and selection boundaries without silent exits|
|f4df55f|T0|A|A|A|test(lifecycle): verify numeric background duration resets once across Ability and page callbacks|
|6d4291b|T0|D|D|D|test(handoff): verify race budgets, proof-only samples and late response rejection|
|88d7da5|T0|A|A|A|test(proxy): distinguish warm delays from live routes and fence cellular validation by epoch|
