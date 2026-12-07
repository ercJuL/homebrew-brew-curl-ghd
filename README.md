# brew-curl-ghd

`brew-curl-ghd` 是一个第三方 Homebrew tap：让 Homebrew 的普通文件下载交给
[Ghost Downloader](https://github.com/XiaoYouChR/Ghost-Downloader-3) 的分段下载器完成，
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

每次下载时，适配器会启动一个**仅监听 127.0.0.1、随机路径、只服务一次**的本地中继，
用 `ghd add <中继地址> --folder <私有暂存目录> --name <输出名>` 建立任务，
读取本次任务 ID 后只用该 ID 调用 `ghd wait`。中继把 Ghost 的每个 HTTP 请求转成一次
**原生 curl 传输**，因此：

- 上游 TLS 由 Homebrew 选中的 curl 逐次验证，遵循系统与 Homebrew 的证书配置；
- 重定向交给 curl，并保持 `--proto-redir` 的 HTTPS 限制；
- 代理、Cookie、curl 配置文件仍按 curl 的规则；启动时若检测到这些会改变语义的配置，
  该请求直接交回 curl；
- Ghost 只看到回环地址，从不接触上游 URL、认证头或签名参数。

Ghost 负责分段、并发和落盘；适配器在任务成功且文件大小与探测结果一致后，
才把完整文件原子交付到 Homebrew 的暂存路径，并自行设置 `--remote-time` 对应的修改时间。
任何一步异常都会按原命令行重新执行 curl，语义、退出码与 Homebrew 自带校验不变。

### 实际覆盖范围

| 请求 | 行为 |
|---|---|
| 普通公开 HTTP(S) 单文件下载（`--location --output`，无 Cookie、无额外认证头） | Ghost 下载 |
| `https://ghcr.io/v2/homebrew/core/<公式路径>/blobs/sha256:<64hex>`，经 `--header @-` 传入 Homebrew 固定的公开匿名头部 | Ghost 下载，交付前核对文件 SHA-256 等于该 blob 摘要 |
| 典型 `brew fetch hello` 的 bottle 正文 | Ghost 下载（已实测） |
| 同一 `brew fetch hello` 的 bottle manifest | curl（该请求把匿名令牌作为普通 `--header` 传入，安全回退） |
| 初始 URL 含敏感 query，或 Homebrew 先解析出带签名参数的 cask 地址 | curl |
| 需要续传、请求体、头部探测、多 URL 或未知选项的调用 | curl |

`brew fetch` 之外的元数据、API 请求和 GHCR 认证交换始终由 curl 处理。

当适配器收到普通公开 HTTPS URL 时，可以经原生 curl 跟随 HTTPS 重定向并把正文流式交给 Ghost。重定向目标及其签名参数始终留在 curl 进程内。

## 环境前提与实测范围

- Homebrew 7.0.19 与 Ghost Downloader 4.6.4 已在独立 `HOME`、配置、缓存和 Homebrew 检出的 macOS 上实测。公开 HTTPS formula 源码、`hello` bottle 正文和受控 HTTP 自检由 Ghost 完成。Homebrew 先解析出签名 URL 的 cask 下载由 curl 完成。
- Ghost Downloader 4.6.5 的 `app/cli.py` 和 `tests/test_cli.py` 与 4.6.4 使用相同的 Git blob，因此允许启用。4.6.5 尚无实机验证。
- Ghost 的「下载时验证 SSL 证书」设置需要重启应用才生效。`status` 只读报告它和下载组「保留文件修改时间」的磁盘布尔值。便携安装可用 `HOMEBREW_BREW_CURL_GHD_USER_CONFIG` 指定 `UserConfig.json`。磁盘值无法证明运行中的实例配置。
- 下载中继由原生 curl 验证上游 TLS，并在 `--remote-time` 时应用上游 `Last-Modified`。上游无此响应头时，交付文件使用本地写入时间。
- 中继方案要求 Ghost 直连本地回环地址。如果系统或代理把所有 HTTP 流量强制导走，
  该请求会回退到 curl。

## 已知行为

- Ghost 的任务历史和手工“重试”保存的是本次的回环地址，任务结束后地址失效。
  需要重下时请重新运行 `brew fetch`/`brew install`，不要重试旧任务。
- 本方案不需要修改 shell 启动文件，也不常驻后台进程。
- 设置了 `HOMEBREW_FORCE_BREWED_CURL` 或自己的 `HOMEBREW_CURL_PATH` 时，Homebrew 保留自己的 curl 选择。启用和禁用使用独立的 `brew-curl-ghd.conf`。
- 升级 Homebrew 也会替换 `curl.sh`，loader 随之消失，下载回到 curl。
  升级后重新运行 `brew-curl-ghd enable` 即可，`disable` 时也不会删除别人的改动
  （遇到被改动的标记会报告并保留原文件）。
- 卸载前运行 `brew-curl-ghd disable`，以清除启用配置和 loader。
- 排查分流时可以设置 `HOMEBREW_BREW_CURL_GHD_LOG` 为自己有权写入的日志绝对路径。`backend=ghd outcome=published` 表示 Ghost 已交付完整文件。日志仅记录分流、阶段和原因。

## 许可与来源

本项目以 MIT 许可发布，见 `LICENSE`。安装接入方式参考并改编自
`KKKKeybird/homebrew-brew-curl-aria2`（同一 MIT 署名），其上游 Homebrew 相关组件的
BSD 2-Clause 原文保留在 `LICENSE.Homebrew`。项目与 Homebrew、Ghost Downloader 均无隶属关系。
