# brew-curl-ghd

`brew-curl-ghd` 是一个第三方 Homebrew tap：让 Homebrew 的普通文件下载交给
[Ghost Downloader](https://github.com/XiaoYouChR/Ghost-Downloader-3) 的文件下载器完成，
其余请求仍由 Homebrew 原本选中的 curl 执行。

**0.4.2** 修复 GHCR Bottle Manifest 请求触发 `direct-origin-response` 导致 `brew upgrade` 中止的问题。Homebrew 使用原生 curl 获取清单，Ghost 仍负责下载 Bottle 安装包，适配器会校验 SHA-256。

**0.4.1** 修正安装和升级时误报 Ghost 未启用的提示。运行 `brew-curl-ghd status` 可查看当前下载器，已选用 Ghost 时无需重新启用。
**0.4.0** 为交互式 Cask 下载接入 Homebrew 原生进度条，修复 Ghost 预分配文件导致进度提前满格的问题。支持 Warp 稳定版 DMG 原地址直连，并适配 Homebrew 拆分后的下载模块。
**0.3.1** 修复了 Ghost 预设 Cookie 非空时误触发 `direct-preset` 回退的问题。直连时按预设中的原键名传入空值，无需修改 Ghost 配置。

安装本身**不会**改变任何下载行为，只有显式运行 `brew-curl-ghd enable` 才会接管。

```sh
brew tap ercJuL/brew-curl-ghd
brew trust ercJuL/brew-curl-ghd
brew install ercJuL/brew-curl-ghd/brew-curl-ghd
brew-curl-ghd status      # 查看实际选择、Ghost 能力与已知配置
brew-curl-ghd enable      # 可逆地接入
brew-curl-ghd test        # 端到端自检
brew-curl-ghd disable     # 恢复 Homebrew 原本的 curl
```

Ghost Downloader 需要单独安装（例如 `brew install --cask ghost-downloader`），
并在应用内安装命令行工具，使 `ghd` 出现在 `PATH` 中。

在 macOS 上，先手动启动一个当前用户的 Ghost 实例。本适配器只连接现有应用：
每次运行 `ghd add`、`ghd task` 或 `ghd wait` 之前，都会检查
`/usr/bin/getconf DARWIN_USER_TEMP_DIR` 返回的系统用户临时目录里的
`GhostDownloader-<uid>` 是否为当前用户拥有、可连接的 Unix socket。预检仅建立短连接并关闭，不发送任务请求。
仅给 `ghd` 子进程固定该系统目录的 `TMPDIR`；调用者的 `HOME`、`TMPDIR`、curl 与下载暂存目录保持原样。
因此，从不同临时目录启动命令时也会查找同一个现有端点。

未确认现有实例时，status 报告不可达，不执行 ghd；enable/test 返回非零。受保护正文下载
明确失败，普通请求按原参数与未读取的标准输入保留 curl 路径。
预检会记住端点身份，并在每次 CLI 调用前复核；检测到端点替换或移除时停止调用。
该守卫目前只支持 macOS，其他平台直接保留 curl 下载。

Ghost 的 CLI 自身在连接失败时可能启动应用。预检与子进程连接不是原子操作，
所以已有实例恰在这两步之间退出时仍存在竞态，不能保证 CLI 绝不另启实例。
适配器不会自行执行 `open`、发送 GUI 启动命令、修改 Ghost 设置或停止现有任务。
对严格限制单实例的环境，应保持现有应用运行，并在升级或重启 Ghost 期间暂停适配器下载。

## 工作原理

`enable` 在 Homebrew 的 `Library/Homebrew/utils/curl.sh` 安装带标记的 curl loader，
并在 `Library/Homebrew/cask/download.rb` 末尾安装请求级薄桥。启用前核对 curl 选择函数及
cask/下载策略、Downloadable、curl 工具的已审核摘要；未知结构拒绝修改。已验证 Homebrew
7.0.19 等版本，以及拆分下载策略和 curl 模块后的 `4a3ca20c`。该版本逐个校验拆分后的相关文件。
`enable --dry-run` 只检查，重复启用可从
原有仅 loader 的安装升级；安装失败会回滚。`disable` 同时移除两处接入，恢复原始字节；
标记被改动时报告错误并保留文件。可复核：

```sh
git -C "$(brew --repository)" diff -- Library/Homebrew/utils/curl.sh Library/Homebrew/cask/download.rb
```

具备 SHA-256 的公开 HTTPS cask 仍可使用 Ghost 原地址直连。薄桥只扩展该 cask 的标准
`CurlDownloadStrategy` 实例，保存声明 URL 原串，并通过匹配实际 URL、输出路径的正文
子进程环境传递请求信息。公开头仅接受 `Accept`、`Accept-Language`、`User-Agent` 单值字段。
公开请求不能满足直连条件时继续采用既有中继；元数据、API、HEAD、续传和其他未接管请求仍交 curl。

Warp 稳定版的 `https://app.warp.dev/download/brew?version=v0.YYYY.MM.DD.hh.mm.stable_NN&package=dmg`
由 Homebrew 先解析文件名，再把完整声明地址交给 Ghost。此规则仅匹配该域名、路径和参数格式。
排查时，`transport=original-url` 表示 Ghost 直接请求原地址。`relay=stream` 表示 Ghost
从本地中继接收正文，由 curl 连接上游。缓存命中时不会创建新任务。

GHCR Bottle、带源站认证的文件以及可重复使用的签名 URL，默认尝试真实上游直连。三类可以
重叠：签名 URL 保留原始编码、参数顺序、重复键和值，通过 `ghd add <真实上游 URL>` 提交；
必要的公开头以重复 `--header 'NAME: VALUE'` 传递。Ghost 直接写入指定绝对父目录和原文件名，
适配器仅等待本次返回的任务 ID。下载正文不会通过本地中继。

**当前 Ghost 不能安全携带源站认证头直连经过任意重定向的原 URL。** HTTP worker 会把最终
URL 用于后续分段或重试，并再次附带原任务头。因此适配器绝不把源站认证、Cookie、代理认证
或任意自定义源站字段交给 Ghost。可行的下载路径是：

- Homebrew 已解析出 HTTPS 下载地址时，保留该地址和它的头部删除规则：跨源删除全部 caller
  字段，同源跳转不恢复 Authorization。受保护的 Cask 不会被改回带凭据的声明地址。
- 没有已解析地址且原 URL 没有签名时，仅对常规原站做一次不跟跳、不自动重试的 HEAD（GHCR 例外见下文），以
  stdin 传递必要头，要求得到唯一、合法且含签名参数的 HTTPS Location。Ghost 收到该
  Location 原串和安全公开头，不会收到源站头。HEAD 不会访问签名目标。
- 原 URL 已有签名却仍需要源站认证、没有可用签名 Location、包含代理认证、用户信息、
  重复同名字段、Cookie/jar、Range/条件头或其他无法等价的会话语义时，返回脱敏失败。

这意味着 GHCR 通常提交的是 blob 原站授权后给出的签名 CDN URL，而非原始 blob URL。
原始 `https://ghcr.io/v2/homebrew/core/<公式路径>/blobs/sha256:<64hex>` 的摘要仍保留，
Ghost 完成后必须全文件核对 SHA-256，错误不能报告成功。

认证下载的发现请求分两种：常规源站使用一次不跟跳、不重试、不写正文的 HEAD；GHCR 的
`/blobs/sha256:...` 使用一次不跟跳、不重试、`--range 0-0` 的 GET，响应头经独立文件
描述符捕获、正文经有界管道读取并在超出上限时停止，只有响应头才披露签名 CDN，实际行为以
`libexec/curl-ghd` 为准。有界 GET 只访问 unsigned blob 原站，不会访问签名目标；两种发现
路径得到的 Location 都必须唯一、合法、含签名参数且是 HTTPS。两者都不把源站凭据交给 Ghost，但都不能证明
后续 GET 不会跳转；安全边界依赖于提交给 Ghost 的头已经没有源站凭据。

**完整签名 URL 会进入 Ghost 信任范围。** 本机进程查看命令行、Ghost 任务持久化、历史和日志
都可能看到它。适配器的日志只写分类与脱敏原因，这不能消除 Ghost 或进程参数的可见性。
签名到期后，旧任务不能保证可恢复。明确要求一次性语义的请求（如 `one_time`、`single_use`、
`once` 标志）会被拒绝；这些标志不能识别所有一次性服务。Ghost 自己会先做 Range GET
探测，再下载或重试，所以使用者必须确保签名链接可重复使用；适配器不再额外探测签名目标，
也不为补响应头而重放链接。

Ghost CLI 将传入头按确切键名与运行中 GUI 的当前预设合并。适配器只读系统账号目录下的
`GhostDownloader/UserConfig.json`，检查所选预设的结构、归属、写权限、重复键和受审计字段，
再以相同大小写逐任务覆盖公开头或清空不需要的字段。合法预设中的单个 Cookie 键，无论原值
是否为空，都按原键名向 `ghd add` 传一次空值，例如 `--header 'cookie:'`。预设没有 Cookie 时，
适配器不额外添加该头。预设 Cookie 的值不会进入命令行或日志。
配置缺失、不可信、字段未知或含认证/代理认证头时，受保护直连会失败。调用方提供的 Cookie
仍会被拒绝。`HOMEBREW_BREW_CURL_GHD_USER_CONFIG` 只影响 status，不能替换实际下载的预设判定。
**磁盘预设可能与运行中 GUI 的预设不同。** CLI 无法读取或禁用实时预设。如果运行中的 Cookie
键与磁盘记录的键名不同，逐键覆盖可能失效。

Ghost 目前没有返回实际 GET 响应头链的 CLI，也没有每任务等价的 HTTPS 跳转协议限制。
受保护请求若显式要求 `--dump-header`、`-D`、`--proto-redir` 或设置
`HOMEBREW_NO_INSECURE_REDIRECT`，会在 add 前失败，保留响应头目标，不会伪造 200/HEAD
元数据。签名 Cask 可使用 Homebrew 原有的元数据命名路径；要求正文响应才能确定文件名的
请求仍需按此限制处理。普通请求的真实响应头仍由既有单源中继收集，文件名解析保持原语义。

其余可接管文件继续使用随机路径的 `127.0.0.1` 中继：原生 curl 处理 TLS、代理、跳转和
响应头，Ghost 写目标。可重复的普通请求按 Range 中继；需要状态的普通请求使用单源串流，
保持有界 pipe 背压且不缓存整包。未接管请求在读取 stdin 或联系上游之前按原参数交回 curl。

适配器按真实工作目录解析 `-o/--output`，保留空格与 `.incomplete`。同一目标用独占声明协调，
验证父目录、文件 inode、所有权、单链接、任务名和已知大小；不复制、移动或硬链交付文件。
add 改名、add/wait 失败、任务响应无效、输出或摘要错误均返回非零，不会在提交后自动重下，
也不删除部分文件、旁文件或其他任务。Homebrew 自身的最终 SHA-256 检查继续生效。

### 实际覆盖范围

| 请求 | 行为 |
|---|---|
| SHA-256 公开 HTTPS Cask，公开单值头 | Ghost 收到声明原串；不满足既有直连条件时保留普通中继 |
| 可重复签名 URL，无源站秘密和会话语义 | Ghost 收到原串及公开头，不增加适配器探测 |
| GHCR Bottle Manifest（`/v2/homebrew/core/…/manifests/<摘要或标签>`） | 由 Homebrew 选定的 curl 按原请求获取 JSON，保留认证头和内容协商，不创建 Ghost 任务 |
| GHCR blob（仅 unsigned `/blobs/sha256:...`） | 原站单次不跟跳、1 字节 GET（不落盘）解析签名 HTTPS CDN；剥除全部源站头，Ghost 直连 CDN，保留原 blob SHA-256 核验 |
| 其他源站认证文件，原 URL 无签名且需要源站头 | 复用 Homebrew 解析结果，或原站单次不跟跳 HEAD；剥除全部源站头，Ghost 直连签名 HTTPS Location，保留已知大小与命名 |
| 签名 Cask 已被 Homebrew 解析到 HTTPS CDN | 使用解析地址，保留头部删除规则和已知文件名 |
| 受保护下载需真实 GET 响应头、严格跳转策略、一次性/会话语义，或无法安全解析 | add 前脱敏失败；不静默中继，不重放签名 |
| 普通 HTTP(S) 单文件，未进入上述类别 | 既有 Range/单源中继，Ghost 写目标 |
| 续传、请求体、HEAD、多 URL、未知 curl 选项 | 读取 stdin 和正文传输前交回原生 curl |
| 输出/旁文件已存在、目标忙、任务失败、命名或 SHA 错误 | 非零，保留已有和部分文件，不自动重下 |

`brew fetch` 之外没有 `--location --output` 的元数据、API 请求和 GHCR 认证交换仍由 curl 处理。

并行升级时，如果一个必需的下载失败，Homebrew 可能提前退出。已提交给 Ghost 的其他直连任务仍可继续，
适配器不会自动删除任务或半成品。先检查 Homebrew 最后的报错，等相关任务结束后再重试升级。

输出声明一旦取得，任何异常都会返回失败，避免竞争中的覆盖和重复请求。输出或旁文件
已存在时也直接拒绝；请先核对已有文件，或由 Homebrew 选择新的下载目标。

## 环境前提与实测范围

- Homebrew 7.0.19 与 Ghost Downloader 4.6.4 的既有安装接入已在独立 `HOME`、配置、缓存和 Homebrew 检出的 macOS 上实测。当前直接输出和敏感请求的覆盖范围以本地回归为准，真实 Ghost 与 cask 下载需单独验收。
- enable/status 只要求实际可执行的 `ghd` 和现有实例，不查询 Ghost 版本、不设版本白名单。`test` 实际执行 add/wait 检验下载路径。显式配置的 ghd 路径无效时失败，不替换成系统客户端。
- Ghost 的「下载时验证 SSL 证书」设置需要重启应用才生效。`status` 只读报告它和下载组「保留文件修改时间」的磁盘布尔值。便携安装可用 `HOMEBREW_BREW_CURL_GHD_USER_CONFIG` 指定 `UserConfig.json`。磁盘值无法证明运行中的实例配置。
- Ghost 直连采用运行中 GUI 的 TLS 设置；所审阅源码的证书验证默认值为 `false`。
  `status` 磁盘布尔值不能证明运行中配置。适配器不调整 GUI，也不通过重下验证正文 TLS。
  Ghost 采用 `Policy.limited(10)`，其协议限制、证书和跳转语义与 curl 有差异；强制严格
  跳转策略的受保护请求因此失败。
- 中继仍由原生 curl 验证上游 TLS，并在 `--remote-time` 时应用上游 `Last-Modified`。
  直连使用 Homebrew 已解析的修改时间（若有），否则保留 Ghost 文件时间；最终 Homebrew
  SHA-256 检查继续生效，校验失败照常报错。
- 中继方案要求 Ghost 直连本地回环地址。如果系统或代理把所有 HTTP 流量强制导走，
  创建任务前可回退 curl；开始传输后返回非零。
- 本次检查了已安装 HTTP probe/worker，并对照 [CLI 头合并与结果](https://github.com/XiaoYouChR/Ghost-Downloader-3/blob/v4.6.6/app/cli.py)、
  [HTTP 客户端](https://github.com/XiaoYouChR/Ghost-Downloader-3/blob/v4.6.6/app/client.py)、
  [探测](https://github.com/XiaoYouChR/Ghost-Downloader-3/blob/v4.6.6/features/http_pack/pack.py) 与
  [worker](https://github.com/XiaoYouChR/Ghost-Downloader-3/blob/v4.6.6/features/http_pack/task.py)。
  这些是行为证据，不能替代真实下载验收；本次新增分支使用假凭据与模拟 CLI 检查，未运行真实 Ghost 任务。

## 已知行为

- 普通中继任务历史保存的是临时回环地址，任务结束即失效；直连历史保存真实签名地址，
  也可能到期。需要重下时重新运行 brew，请勿依赖旧任务重试。
- 本方案不需要修改 shell 启动文件，也不常驻后台进程。
- 设置了 `HOMEBREW_FORCE_BREWED_CURL` 或自己的 `HOMEBREW_CURL_PATH` 时，Homebrew 保留自己的 curl 选择。启用和禁用使用独立的 `brew-curl-ghd.conf`。
- 升级 Homebrew 也会替换 `curl.sh`，loader 随之消失，下载回到 curl。
  升级后重新运行 `brew-curl-ghd enable` 即可，`disable` 时也不会删除别人的改动
  （遇到被改动的标记会报告并保留原文件）。
- 卸载前运行 `brew-curl-ghd disable`，以清除启用配置和 loader。
- 排查分流时可以设置 `HOMEBREW_BREW_CURL_GHD_LOG` 为自己有权写入的日志绝对路径。`backend=ghd outcome=published` 表示 Ghost 已交付完整文件。`relay=upstream-range` 表示中继已收到并验证上游 206 和对应范围。日志只记录分类、阶段和原因。

## 终端下载进度

在交互终端中，接入原地址桥的 Cask 正文下载会在 Homebrew 原生队列显示进度。
Ghost 可能在开始时就把文件扩展到最终大小，所以适配器在创建任务前先报告 0 字节。
随后约每秒用 `ghd task <本次任务 ID>` 查询一次，按 `fileSize` 和 `progress` 换算已收字节。
Ghost 4.7.3 的百分比只精确到 0.1%，显示值是估算值。下载结果仍由 `ghd wait` 和原有校验决定。

每次请求单独创建私有临时目录，只原子写入字节数和总大小，命令退出时清理。
对于 Ghost 确认总大小未知的顺序流，显示已写入字节数，不计算百分比。
查询失败或超时时保留上次可用进度，首次取得有效数据前可能显示 0。
查询不会阻塞 Homebrew 的界面线程。静默模式和非交互输出不轮询，原生 curl 回退仍按文件大小显示。

## 发布新版本

在同一次提交中提高 `libexec/homebrew-compat.rb` 的 `VERSION`（正式版 `X.Y.Z`），
并更新 `README.md`。把这笔版本提交推到 `main` 并让它成为该次推送的最新提交。
等 macOS 和 Linux 两组 CI 测试通过后，GitHub Actions 会在受测提交上创建 `vX.Y.Z`
源码标签，生成一笔仅更新 Formula 的 `tag`、`revision`、`version` 的后续提交，
再发布正式 GitHub Release。常规推送、PR 和启用工作流的提交无需发布。

发布失败时可在 GitHub Actions 重新运行原 CI 流程。当前 `main` 仍是该源码提交或由它
直接生成的 Formula 提交时，重跑会核对并沿用已经成功的步骤。若 `main` 已推进，
陈旧流程会停止；请以更高的版本号重新提交和推送。冲突的标签或 Release 需要维护者
先核实，工作流会保留现有对象。仓库规则需要允许内置 `GITHUB_TOKEN` 创建源码标签、
提交 Formula 更新和创建 Release。

## 许可与来源

本项目以 MIT 许可发布，见 `LICENSE`。安装接入方式参考并改编自
`KKKKeybird/homebrew-brew-curl-aria2`（同一 MIT 署名），其上游 Homebrew 相关组件的
BSD 2-Clause 原文保留在 `LICENSE.Homebrew`。项目与 Homebrew、Ghost Downloader 均无隶属关系。
