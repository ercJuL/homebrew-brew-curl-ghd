# VERSION 驱动的正式发布

## Why

每次发布都需要手工设置 Formula 的源码标签、提交和版本，重复操作容易把 Formula 指向错误的源码。

## What Changes

- 保留 macOS 和 Linux CI，将正式发布置于两组测试成功之后。
- 从受测提交中的严格递增 `VERSION` 生成源码标签、Formula 更新和正式 Release。
- 在重跑时核对已创建的对象，拒绝冲突及陈旧分支写入。
