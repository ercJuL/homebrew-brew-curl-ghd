# brew-curl-ghd

`brew-curl-ghd` 是一个第三方 Homebrew tap：让 Homebrew 的普通文件下载交给
[Ghost Downloader](https://github.com/XiaoYouChR/Ghost-Downloader-3) 的分段下载器完成，
其余请求仍由 Homebrew 原本选中的 curl 执行。

安装本身**不会**改变任何下载行为，只有显式运行 `brew-curl-ghd enable` 才会接管。

```sh
brew tap ercJuL/brew-curl-ghd
brew install ercJuL/brew-curl-ghd/brew-curl-ghd
brew-curl-ghd status      # 查看实际选择、Ghost 版本与已知配置
brew-curl-ghd enable      # 可逆地接入
brew-curl-ghd test        # 端到端自检
brew-curl-ghd disable     # 恢复 Homebrew 原本的 curl
```

Ghost Downloader 需要单独安装（例如 `brew install --cask ghost-downloader`），
并在应用内安装命令行工具，使 `ghd` 出现在 `PATH` 中。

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
| cask 的 GitHub 发布地址等带签名 query 的跳转 | curl（签名参数不交给 Ghost） |
| 需要续传、请求体、头部探测、多 URL 或未知选项的调用 | curl |

`brew fetch` 之外的元数据、API 请求和 GHCR 认证交换始终由 curl 处理。

## 环境前提与实测范围

- Homebrew 7.0.19：已在本机隔离前缀（独立 `--repository`、`HOME`、`XDG_CONFIG_HOME`、缓存）实跑。
  该版本里 `select_tool` 会把 `HOMEBREW_CURL_PATH` 当作建议值，在可用的系统 curl 存在时跳过它，
  因此需要上面的 loader。`enable` 以 `setup_curl` 的内容摘要作为判据：结构未知就拒绝，不按其他版本猜测。
  公开 HTTPS 单文件与 `disable`。
- Ghost Downloader 4.6.5：仅核对上游 `app/cli.py`、`tests/test_cli.py` 与 4.6.4 是同一 Git blob，
  CLI 接口一致，因此允许启用；未在本机安装 4.6.5 实跑。
- 由于中继只使用 127.0.0.1 的明文 HTTP，本方案**不依赖** Ghost 的
  “下载时验证 SSL 证书”设置，也不依赖“保留文件修改时间”：前者由 curl 完成，
  后者由 `--remote-time` 与探测到的 `Last-Modified` 完成。
  `status` 仍会以只读方式报告这两项磁盘配置值，方便核对；磁盘值不代表正在运行的实例状态。
- 中继方案要求 Ghost 直连本地回环地址。如果系统或代理把所有 HTTP 流量强制导走，
  该请求会回退到 curl。

## 已知行为

- Ghost 的任务历史和手工“重试”保存的是本次的回环地址，任务结束后地址失效。
  需要重下时请重新运行 `brew fetch`/`brew install`，不要重试旧任务。
- 本方案不需要修改 shell 启动文件，也不常驻后台进程。
- 升级 Homebrew 也会替换 `curl.sh`，loader 随之消失，下载回到 curl。
  升级后重新运行 `brew-curl-ghd enable` 即可，`disable` 时也不会删除别人的改动
  （遇到被改动的标记会报告并保留原文件）。
- 卸载前请先 `brew-curl-ghd disable`，否则 loader 会指向已删除的适配器。这种情况下
  Homebrew 只会回退到原生 curl 并打印一条提示。

## 许可与来源

本项目以 MIT 许可发布，见 `LICENSE`。安装接入方式参考并改编自
`KKKKeybird/homebrew-brew-curl-aria2`（同一 MIT 署名），其上游 Homebrew 相关组件的
BSD 2-Clause 原文保留在 `LICENSE.Homebrew`。项目与 Homebrew、Ghost Downloader 均无隶属关系。
