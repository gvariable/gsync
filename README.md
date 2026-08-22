# gsync

内网可以访问到 public GitHub，没有别的公网出口。gsync 拿一个 public repo 的分支当中转：公网侧 `gsync push` 把目录打包加密推到指定分支（`gsync init` 时定下，建议用自己的名字），内网侧 `gsync pull` 拉下来解密展开，`--ttl` 到期（默认 10 分钟）自动删掉该分支。内容端到端加密，每个 collaborator 一对[age](https://github.com/FiloSottile/age) 密钥，公钥列在 `master:recipients.txt`，push 时一次加密给列表里所有人，各人用自己的私钥解，加人删人推一次 master 就生效。删分支不等于内容消失，见文末[安全模型](#安全模型)。


## Setup


安装 `gsync` sh 脚本以及依赖 `git`/`tar`/`gzip`/`xargs` + `age`：

```sh
mkdir -p ~/.local/bin
curl -fsSL https://raw.githubusercontent.com/gvariable/gsync/master/gsync -o ~/.local/bin/gsync
chmod +x ~/.local/bin/gsync
brew install age            # 或 apt/dnf install age
gsync init alice            # 换成你自己的名字
```

`gsync init <branch>` 做两件事。

生成一对 age 密钥：

- **私钥** `~/.config/gsync/key.age`（0600）。只留本机，不提交、不外传。
- **公钥** `age1...` 加到 `master:recipients.txt` 之后，就可以使用 `gsync pull` 解密了。

以及把 `<branch>` 记进 `~/.config/gsync/config`，之后 `push` / `pull` 默认都走这条分支。**建议用自己的名字**（`alice`、`gpl`），每人一条互不干扰——共用一条分支的话，你推的东西会被别人 `-f` 覆盖掉。想改名重跑 `gsync init <新名字>` 即可，config 里其它设置原样保留。

owner 一次性做的：

1. public repo，`gsync` / `recipients.txt` / `README.md` 推到 `master`
2. `master` ruleset：restrict updates + deletions、block force push，bypass 只放自己
3. 加 collaborator（write）
4. 收公钥进 `recipients.txt`（**注释单独成行**，age 不接受 `age1xxx # alice` 这种行尾注释）

## 用法

```sh
gsync push ./tree                      # 公网侧，Git 工作树中的 ignored 文件默认排除
# pushed 12KB to gvariable/gsync alice, encrypted to 3 recipient(s)
# auto-clear in 10m

gsync pull ~/work                      # 内网侧，默认从自己那条分支拉
# pulled into /home/you/work

gsync pull -b bob ~/work               # 拉 bob 推的东西
```

```sh
gsync init <branch>
gsync push [-b <branch>] [--ttl 10m] [-f] [--include-ignored] <path>...
gsync pull [-b <branch>] [dest]
gsync status [-b <branch>]        # 查看分支状态
gsync clear [-b <branch>]         # 立即删掉分支
gsync doctor                      # 依赖检测
```

每人一条自己的分支，`init` 时定下；`-b` / `--branch` 临时指向别的分支，拉别人推的东西就靠它。分支上还有未过期内容时 push 被拒，`-f` 覆盖。上限 90MB。

配置 `~/.config/gsync/config`（`init` 生成）：`GSYNC_REPO` / `GSYNC_TTL` / `GSYNC_IDENTITY` / `GSYNC_BRANCH`，另认 `GSYNC_REMOTE`、`GSYNC_CACHE`。优先级是命令行 `-b` > 环境变量 > config。`GSYNC_BRANCH` 没有内置默认值，没配过就直接报错让你先跑 `init`——老用户升级后跑一次 `gsync init <自己名字>` 即可。

如果待推送路径位于 Git 工作树内，`push` 默认使用 Git 的标准 ignore 规则（`.gitignore`、`.git/info/exclude` 和全局 excludes），但 tracked 文件仍会被包含。使用 `--include-ignored` 可把 ignored 文件也纳入。非 Git 路径保持原有的原样打包行为。


## 实现

`tar | gzip | age` 的结果作为单个 blob `p`，装进一个 orphan commit
（author/committer/message 全为 `x`），force-push 到你那条分支。全程 git plumbing，不需要 worktree。

GC：push 后 fork 一个脱离终端的进程，TTL 到期删分支；删之前校验 ref 仍指向自己那个 commit， 否则跳过 —— 不然会删掉别人在这期间 `-f` 推的内容。兜底是下次 push 直接覆盖。


## 安全模型

**删除不等于消失。** force-push 覆盖或删分支后，commit 仍可经 SHA 从 web/API 读到；CFOR 让 fork network 里的对象更难清掉；删库重建要 owner 权限，不算常规手段。 所以 TTL 和 `clear` 只为整洁，**不提供机密性** —— 机密性完全由 age 承担，没有第二层。

只有 payload 是加密的，**分支名、时间、大小、pusher 身份都公开**（`api.github.com/users/<user>/events` 会列出 PushEvent）。commit message 和 author/committer 已固定为 `x`，不会泄露真实姓名和邮箱。相应地，别传绝对不能泄露的东西。

撤销不追溯：从 `recipients.txt` 删掉某人只对后续 push 生效，他仍能解开此前推过的内容。

其它取舍：不用 openssl（macOS 上是 LibreSSL，`-pbkdf2` 未必可用且会静默退化到 MD5 的 `EVP_BytesToKey`；age 自带 AEAD，省掉手拼 encrypt-then-MAC）。不用 Actions 做 GC（cron 延迟大，且 public repo 60 天无 push 会禁用 scheduled workflow）。GitHub ToS 不允许拿 GitHub 当文件存储／CDN，低频小体积自用尚可，别当同步盘。

## 开发

```sh
test/e2e.sh    # 端到端，本地 bare repo 顶替 GitHub，不联网
test/ttl.sh    # --ttl 的后台清理（要等几秒）
```
