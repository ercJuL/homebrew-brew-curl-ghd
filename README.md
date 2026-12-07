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

`enable` 只在 Homebrew 自己的 `Library/Homebrew/utils/curl.sh` 里插入一小段带标记的
`setup_curl` loader，位置在 `select_tool curl` 之后、`HOMEBREW_CURL="${HOMEBREW_SELECTED_TOOL:-/usr/bin/false}"`
之前。它会先校验这段函数的内容摘要，只对已审核的结构生效；来源或结构不符就拒绝并保持原样。
`disable` 只删除这段带标记的 loader，`git -C "$(brew --repository)" diff --exit-code -- Library/Homebrew/utils/curl.sh`
可复核恢复结果。

每次下载时，适配器按调用进程的真实工作目录解析 `-o/--output`，把绝对父目录与原文件名
交给 `ghd add <中继地址> --folder <绝对父目录> --name <原文件名>`。带空格的路径和
Homebrew 选择的 `.incomplete` 后缀都会保留。读取本次任务 ID 后，只等待这个 ID；
Ghost 直接写入该路径，完成文件不会经过复制、移动或硬链交付。

中继仅监听 `127.0.0.1`，地址使用随机路径，任务结束后失效。上游 TLS、代理、认证、
重定向及 `--proto-redir` 限制都由 Homebrew 选中的原生 curl 执行，Ghost 只接触回环 URL，
不接触上游 URL、签名、认证头或 Cookie。适配器按请求状态选择两种传输方式：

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
| HTTP(S) 单文件下载（`--location --output`），含签名 query、URL 用户信息或片段 | Ghost 直接写入，使用上游 Range |
| 普通/重复的 `--header/-H`，以及 `--cookie /dev/null` | 上游 Range，认证头只交给 curl |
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
- 下载中继由原生 curl 验证上游 TLS，并在 `--remote-time` 时应用上游 `Last-Modified`。上游无此响应头时，交付文件使用本地写入时间。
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
