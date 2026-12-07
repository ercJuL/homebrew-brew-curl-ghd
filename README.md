# brew-curl-ghd

`brew-curl-ghd` 是一个第三方 Homebrew tap：让 Homebrew 的普通文件下载交给
[Ghost Downloader](https://github.com/XiaoYouChR/Ghost-Downloader-3) 的文件下载器完成，
其余请求仍由 Homebrew 原本选中的 curl 执行。

安装本身**不会**改变任何下载行为，只有显式运行 `brew-curl-ghd enable` 才会接管。

```sh
brew tap ercJuL/brew-curl-ghd
brew trust ercJuL/brew-curl-ghd
brew install ercJuL/brew-curl-ghd/brew-curl-ghd
brew-curl-ghd status      # 查看实际选择、Ghost 版本与已知配置
brew-curl-ghd enable      # 可逆地接入
brew-curl-ghd test        # 端到端自检
brew-curl-ghd disable     # 恢复 Homebrew 原本的 curl
```

Ghost Downloader 需要单独安装（例如 `brew install --cask ghost-downloader`），
并在应用内安装命令行工具，使 `ghd` 出现在 `PATH` 中。

在 macOS 上，先手动启动一个当前用户的 Ghost 实例。本适配器只连接现有应用：
每次运行 `ghd --version`、`ghd add` 或 `ghd wait` 之前，都会检查
`/usr/bin/getconf DARWIN_USER_TEMP_DIR` 返回的系统用户临时目录里的
`GhostDownloader-<uid>` 是否为当前用户拥有、可连接的 Unix socket。预检仅建立短连接并关闭，不发送任务请求。
仅给 `ghd` 子进程固定该系统目录的 `TMPDIR`；调用者的 `HOME`、`TMPDIR`、curl 与下载暂存目录保持原样。
因此，从不同临时目录启动命令时也会查找同一个现有端点。

未确认现有实例时，`status` 报告不可达，不执行原生 `ghd`；`enable` 和 `test` 返回非零，下载按原参数和标准输入回退 curl。
预检会记住端点身份，并在每次 CLI 调用前复核；检测到端点替换或移除时停止调用。
该守卫目前只支持 macOS，其他平台直接保留 curl 下载。

Ghost 4.6.4/4.6.5 的 CLI 自身在连接失败时可能启动应用。预检与子进程连接不是原子操作，
所以已有实例恰在这两步之间退出时仍存在竞态，不能保证 CLI 绝不另启实例。
适配器不会自行执行 `open`、发送 GUI 启动命令、修改 Ghost 设置或停止现有任务。
对严格限制单实例的环境，应保持现有应用运行，并在升级或重启 Ghost 期间暂停适配器下载。

## 工作原理

`enable` 在 Homebrew 的 `Library/Homebrew/utils/curl.sh` 安装带标记的 curl loader，
并在 `Library/Homebrew/cask/download.rb` 末尾安装请求级薄桥。启用前核对 curl 选择函数及
cask/下载策略、Downloadable、curl 工具的已审核摘要；未知结构拒绝修改。已验证 Homebrew
7.0.19 和包含相同下载调用点的另一组后续源码摘要。`enable --dry-run` 只检查，重复启用可从
原有仅 loader 的安装升级；安装失败会回滚。`disable` 同时移除两处接入，恢复原始字节；
标记被改动时报告错误并保留文件。可复核：

```sh
git -C "$(brew --repository)" diff -- Library/Homebrew/utils/curl.sh Library/Homebrew/cask/download.rb
```

具有 SHA-256 校验的公开 HTTPS cask 使用 Ghost 原地址直连。薄桥从 `cask.url` 保存声明原串，
只扩展该 cask 的标准 `CurlDownloadStrategy` 实例；即使 Homebrew 元数据探测先解析出不同 CDN，
正文命令仍将声明原串传给 `ghd add <原地址> --folder <绝对父目录> --name <原文件名>`。
Ghost 自己请求源站并跟随跳转；不依赖域名、软件名或文件名反推地址。

适配器按调用进程的真实工作目录解析 `-o/--output`，保留空格及 `.incomplete` 后缀。读取本次
任务 ID 后只等待这个 ID；Ghost 直接写入该路径，完成文件不会经过复制、移动或硬链交付。
桥接信息只通过匹配实际 URL、输出路径的正文命令的子进程环境传递，不修改 Homebrew 全局
环境，不影响 formula、HEAD、自定义策略或续传，也不会把内部标记传给原生 curl。

直连目前接受 `Accept`、`Accept-Language`、`User-Agent` 的单值头，包括 Homebrew 默认头。
声明 specs 在 Homebrew 因跳转删除头部之前判定；字典无法等价的重复头、认证头、Cookie、
Cookie jar、stdin 头等保留下面的中继模式。普通查询只接受明确公开的 `download=1/true`、
`raw=1/true`（不重复）；允许短的普通页面锚如 `#section`，声明原串的 query/fragment 原样进入
Ghost argv。用户信息、签名/认证及未知查询参数、含凭据关键字或复杂内容的片段继续中继，
不会仅因缺少 `sig` 就认定公开。

Ghost CLI 用重复 `--header 'NAME: VALUE'` 合并 GUI 的 `Network.HeadersPresets`，
`CurrentHeadersPreset` 选择其中一项；预设可为 JSON 字符串。直连仅检查实际系统账号目录的
Ghost 配置，避免隔离 `HOME` 与真实 GUI 不一致；不修改设置，不报告内容。
`HOMEBREW_BREW_CURL_GHD_USER_CONFIG` 只用于 `status` 诊断，不能改变真实下载的预设判定。
直连只接受公开头及有限浏览器字段：Accept-Encoding、Connection、Cache-Control、Pragma、
DNT、Priority、Upgrade-Insecure-Requests、Sec-Fetch-Dest/Mode/Site/User 和 Sec-CH-UA/Mobile/Platform。
每个预设键均以确切原大小写逐任务覆盖：明确公开头使用本次请求值，Accept 缺省 `*/*`，
Accept-Encoding 使用 `identity`，其他无用字段清空。仅对未声明 Cookie 的公开请求允许将预设
Cookie 逐任务覆盖为空；不将其真实值传给 Ghost CLI 或日志。Authorization、Proxy-Authorization、
未知字段、大小写重复/JSON 重复键、无法解析的预设保留中继。重定向沿用这份任务头，不重新合并预设。
显式设置 `HOMEBREW_NO_INSECURE_REDIRECT` 或要求 `--proto-redir` 时也保留中继，因为 Ghost
没有等价的每任务 HTTPS 跳转限制。直连失败返回非零，避免 Homebrew 按 curl HTTP/2 错误码
自动重试；`ghd add` 开始后不改用中继或 curl 重下。

其余可接管文件使用中继：它仅监听 `127.0.0.1`，地址使用随机路径，任务结束后失效。
上游 TLS、代理、认证、重定向及 `--proto-redir` 限制由 Homebrew 选中的原生 curl 执行；
Ghost 只接触回环 URL，不接触上游签名、认证头或 Cookie。中继按请求状态选择两种方式：

- **Range 中继**：普通文件、可重复的签名 URL、直接传入的普通/重复头，以及 Homebrew
  默认的 `--cookie /dev/null` 使用此模式。先用一字节 Range 确认大小和版本，再把 Ghost
  的每个 Range 经 curl 实时传给上游，验证 206、Content-Range、总长、ETag 和修改时间。
  分段不经过包体临时文件，同一个 Ghost 任务可以重试失败的区间。
- **单源串流**：显式 Cookie 值/文件、Cookie jar、`--header @文件`、多行 `--header @-`
  和调用方指定的 Range/条件头使用同一个 curl 会话。先读取最终响应头，通过有界 pipe
  保持背压；Ghost 的元数据探测只读头，随后唯一的正文 GET 直接把流写入目标。已知长度
  使用 Content-Length，未知长度使用 HTTP chunked，不会预先接收整包或创建包体缓存。

上游不支持 Range 时复用返回的完整响应，或在人工探测被拒绝时用一次正常 GET 转入
单源串流；缺少稳定验证器时也使用单源串流。Cookie/jar 和 stdin 只由该 curl 会话读取
和维护，跨来源凭据仍按原生 curl 的规则处理。任何模式都不保存额外一份包体。

同一目标使用独占声明协调并发适配器。`add` 自动改名、`wait` 失败、来源版本改变或输出
大小不符都会返回非零，不会在创建任务后改用 curl 重下。Range 模式以同一任务的成功
`wait` 判定各段已完成，再核对已验证的正文来源、同 inode、所有权、大小和修改时间。
Ghost 动态拆分时可以消费原响应的前缀后主动断开，再从新范围继续；适配器不会要求这些
响应各自完整结束或重建磁盘覆盖账本。单源模式仍须完整接收唯一响应。普通成功路径不再
全文件重读；GHCR 摘要 URL 仍做必要的完整 SHA-256 校验。失败的部分文件由 Ghost 保留，
适配器不删除输出、旁文件或其他任务。Homebrew 自身的文件校验继续生效。

### 实际覆盖范围

| 请求 | 行为 |
|---|---|
| 有 SHA-256 的公开 HTTPS cask，标准策略，公开单值头 | Ghost 任务显示声明原 URL，Ghost 自己处理跳转并直接写目标 |
| 公开 query `download=1/true`、`raw=1/true` 与短普通锚点 | 原串保留；无需依赖 GitHub/Godot |
| 其他 HTTP(S) 单文件（`--location --output`），含签名、URL 用户信息、敏感/未知 query 或复杂片段 | Ghost 写目标，上游 Range 中继 |
| 普通/重复的 `--header/-H`，以及 `--cookie /dev/null`，不满足直连条件时 | 上游 Range，认证头只交给 curl |
| `--header @文件`、多行 `@-`、显式 Cookie 值/文件、Cookie jar | 单源 curl 串流，Ghost 写入目标 |
| `https://ghcr.io/v2/homebrew/core/<公式路径>/blobs/sha256:<64hex>` | Ghost 下载，并核对 blob SHA-256 |
| 续传、请求体、头部探测、多 URL、未知选项 | 开始上游传输前按原参数和未读取的 stdin 回退 curl |
| 可接管请求的输出或 `.ghd` 旁文件已存在、同一目标正在使用 | 返回非零，保留已有文件 |
| Cookie jar 输出到 stdout，或不带 `--fail` 的非零 `--retry` | curl，保留无法在串流中重放的输出语义 |

例如，Homebrew 传入 `-L -o 'cache/My Package.zip.incomplete' -H @-` 时，Ghost 收到的文件夹
是当前目录下 `cache` 的绝对路径，名字仍为 `My Package.zip.incomplete`。签名参数、Cookie
和 stdin 头部只用于上游 curl，不会出现在 Ghost 命令或适配器的诊断日志里。

输出声明一旦取得，任何异常都会返回失败，避免竞争中的覆盖和重复请求。可接管请求的
输出或旁文件已存在时也会直接拒绝；请先核对已有文件，或由 Homebrew 选择新的下载目标。
`brew fetch` 之外没有 `--location --output` 的元数据、API 请求和 GHCR 认证交换仍由 curl 处理。

## 环境前提与实测范围

- Homebrew 7.0.19 与 Ghost Downloader 4.6.4 的既有安装接入已在独立 `HOME`、配置、缓存和 Homebrew 检出的 macOS 上实测。当前直接输出和敏感请求的覆盖范围以本地回归为准，真实 Ghost 与 cask 下载需单独验收。
- Ghost Downloader 4.6.5 的 `app/cli.py` 和 `tests/test_cli.py` 与 4.6.4 使用相同的 Git blob，因此允许启用。4.6.5 尚无实机验证。
- Ghost 的「下载时验证 SSL 证书」设置需要重启应用才生效。`status` 只读报告它和下载组「保留文件修改时间」的磁盘布尔值。便携安装可用 `HOMEBREW_BREW_CURL_GHD_USER_CONFIG` 指定 `UserConfig.json`。磁盘值无法证明运行中的实例配置。
- Ghost 原地址直连使用运行中 GUI 的 TLS 设置，4.6.4 源码的证书验证默认值为 `false`；
  `status` 读到的磁盘布尔值不能证明运行中实例行为。适配器不会调整 GUI，也不会以 curl
  重新验证或重新下载直连正文。Ghost 的跳转策略为 `Policy.limited(10)`，与 curl 的证书
  验证、协议限制和默认跳转上限存在差异；公开请求选择直连即接受这套现有设置。
- 中继仍由原生 curl 验证上游 TLS，并在 `--remote-time` 时应用上游 `Last-Modified`。
  直连使用 Homebrew 已解析的修改时间（若有），否则保留 Ghost 文件时间；最终 Homebrew
  SHA-256 检查继续生效，校验失败照常报错。
- 中继方案要求 Ghost 直连本地回环地址。如果系统或代理把所有 HTTP 流量强制导走，
  创建任务前可回退 curl；开始传输后返回非零。

## 已知行为

- Ghost 的任务历史和手工“重试”保存的是本次的回环地址，任务结束后地址失效。
  需要重下时请重新运行 `brew fetch`/`brew install`，不要重试旧任务。
- 本方案不需要修改 shell 启动文件，也不常驻后台进程。
- 设置了 `HOMEBREW_FORCE_BREWED_CURL` 或自己的 `HOMEBREW_CURL_PATH` 时，Homebrew 保留自己的 curl 选择。启用和禁用使用独立的 `brew-curl-ghd.conf`。
- 升级 Homebrew 也会替换 `curl.sh`，loader 随之消失，下载回到 curl。
  升级后重新运行 `brew-curl-ghd enable` 即可，`disable` 时也不会删除别人的改动
  （遇到被改动的标记会报告并保留原文件）。
- 卸载前运行 `brew-curl-ghd disable`，以清除启用配置和 loader。
- 排查分流时可以设置 `HOMEBREW_BREW_CURL_GHD_LOG` 为自己有权写入的日志绝对路径。`backend=ghd outcome=published` 表示 Ghost 已交付完整文件。`relay=upstream-range` 表示中继已收到并验证上游 206 和对应范围。日志只记录分类、阶段和原因。

## 许可与来源

本项目以 MIT 许可发布，见 `LICENSE`。安装接入方式参考并改编自
`KKKKeybird/homebrew-brew-curl-aria2`（同一 MIT 署名），其上游 Homebrew 相关组件的
BSD 2-Clause 原文保留在 `LICENSE.Homebrew`。项目与 Homebrew、Ghost Downloader 均无隶属关系。
