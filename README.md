# MacHost

用一个本地应用看清 Mac 上的自动化任务、文件归属和资源边界。安全判断由确定性规则完成，无需模型、云服务或联网。

**第一阶段原型已在一次性 macOS 虚拟机中通过关机和重启锁演练。构建查看器不自动部署保护服务，没有磁盘硬限额或自动清理。** 窗口不修改目标文件，关注路径保存在本机偏好设置。受控执行器仅管理自己派生的进程组，默认因缺少服务而拒绝运行。独立守护服务见[第二阶段](docs/stage2.md)。请勿据此恢复高风险无人值守任务。

## 第一阶段

[开发范围、验收记录与隔离演练门槛](docs/stage1.md) · 构建后可运行 `.build/machost replay 0:20000 60:19000 120:18000 180:17000 240:16000 300:15000`，验证每分钟下降 1 GB 到 15 GB 的决策。只输出模拟结果。

## 为什么要做

监控资源消耗，及时停止受控工作并保留诊断线索。

- [需求与安全边界](docs/requirements.md) · 用户需要知道什么、控制什么、哪些事项必须保留给用户
- [设计与验收路线](docs/design.md) · 观察、执行、隔离、迁移

## 在本机运行

开发验证环境为 macOS 27.2.1、Apple Silicon、Swift 6.4.4 与 Xcode。构建机需要 /usr/bin/timeout 或 Homebrew coreutils 提供的 gtimeout，快照和虚拟机内演练不依赖该程序。构建产物位于 .build/，不需要管理员权限。

```sh
make test
make status
make install
open "$HOME/Applications/MacHost.app"
```

### 保持一个安装入口

- 日常更新先退出 MacHost，在干净的 main 分支执行 `make sync`。只快进到 origin/main，按依赖增量构建，通过本地测试后安装。不会自动定时拉取、重启窗口或升级 Guardian。
- `make build` 只生成独立的 `.build/machost`，各工作树不再生成应用包。`make test` 在临时目录内验证安装和回滚，结束即清理。历史工作树里已有的 .app 不会被扫描或删除。
- `make install` 安装当前检出版本。唯一目标是 `~/Applications/MacHost.app`。先在同一文件系统的隐藏目录签名和核验。内容相同就保留现有应用，有变化才原子替换并复验。拒绝覆盖含陌生文件、链接或签名无效的旧包。发布后校验失败会尝试换回旧包，无法安全恢复时保留暂存目录并报出位置。断电或强制终止时也可能留下隐藏暂存目录。
- 需要回退时可从 Git 检出已验证的版本，在独立工作树测试后用该版本的 `make install`。本流程不保留长期安装副本，仅适用于已包含此安装目标的版本。配置、关注清单和服务不随安装替换。

窗口打开后每秒检查一次 Guardian 心跳，发生变化时重新核实服务，最迟约每 5 秒复核一次。概览清单在前台约每 10 秒更新，也可按 ⌘R 刷新。命令行输出和窗口使用同一份采集及判定代码。输出含本机服务标签，请在分享前脱敏。

| 已实现 | 如何解释 |
|---|---|
| Data 卷当前可用字节 | 文件系统读数，十进制 GB。不能代替独立的 APFS 容器或 Finder 读数 |
| 20 / 15 GB 规则预览 | 20 GB 停发，持续失控到 15 GB 请求关机。按字节比较，含等值。窗口显示单点水位，趋势须用回放 |
| 用户 LaunchAgent 清单 | 当前用户 LaunchAgents 顶层常规 plist，分列显示启停覆盖、加载状态、最近退出和触发条件 |
| 可选历史采样 | 优先使用 Guardian 分钟记录，兼容用户目录下的 diskwatch CSV。见[历史与告警验收](docs/space-feed.md) |

未安装历史采样工具也可以使用实时读数。默认设置不等于已启用，未加载不等于脚本从未运行，退出 0 不保证业务成功。三方应用、Shell、Hook、手动命令和只剩启停记录的标签不一定出现在列表中。

只检查最多 128 个目录项、64 份配置，单份上限 256 KiB。跳过符号链接，不执行配置里的程序。按服务查询有超时，查询失败保留未知。应用不上传本机信息，不保存采样快照，不自动安装启动项。

## 本机概览

窗口顶部始终展示磁盘保护状态。仅当系统域服务正在运行、程序路径匹配、同次开机心跳在 15 秒内且采样有效时显示已启用。橙色提示受限或需核实，恢复锁单列。这里显示守护服务对受控任务的要求，不验证所有进程是否已遵守。无法验证时，容量回退显示 Data 卷读数。近 24 小时曲线使用独立历史采样的容器空闲量，最多读取末尾 8 KiB，间隔超过 45 分钟的点不连线。

窗口和 `.build/machost processes` 从可见进程中筛选常见解释器，包括终端及应用发起的进程。对当前用户的解释器尝试从进程参数提取脚本文件名，仅显示文件名，不保存命令行或环境。文件名、进程名和服务标签仍可能敏感。解释器可能空闲，短任务、内嵌脚本、权限受限和不支持的调用形式可能无法识别。进程与任务有重叠，两个数字不能相加。

窗口和 `.build/machost overview` 额外查看 /Library/LaunchAgents 和 /Library/LaunchDaemons，三个目录合计最多 64 项、每个目录最多读取 128 个目录项。原 status 保留用户目录范围。可选本机说明位于 ~/Library/Application Support/MacHost/tasks.json，最大 128 KiB、128 条。键为服务标签，值含 name、purpose，可选 group、pausedBatch（历史批次）、historical（已知历史标签）、manual（手动工具）、script（同名文件用途提示）、scriptOnly（只提供提示）。说明不能启动任务，文件名匹配不能验证身份。示例

```json
{"org.example.sample":{"name":"示例采样","purpose":"定期记录示例数据","group":"示例","script":"sample.py"}}
```

## 贡献与隐私

使用虚构标签和合成样本编写测试。不要提交真实机器清单、终端输出、日志、科研数据、用户配置、凭证或个人绝对路径。禁止在工作主机上通过填盘、制造内存压力或失控派生进程测试保护逻辑。

## 按需核对 SpinLab（实验）

在普通账户下对静止的、已完整下载的本地副本运行。两个选项可单用。路径用绝对物理路径，不要指向云目录、活跃库或全盘。脚本读取指定目录全部文件计算摘要，不联网、不调用管理员、不改变权限。

```sh
/usr/bin/python3 -I -B Sources/spinlab.py --batch "$input" "$archive" --recovery "$snapshot" "$restored"
```

- 第一条路径是可写输入，第二条是待验封存副本。只报告副本的权限，不把输入判为只读。比对包括隐藏文件、空文件和空目录。副本内部与上层路径分开报告。在个人可写目录下，即使副本本身只读，仍要防止整体被移动。上层目录要求 root 所有且不可写，或带粘滞位并且下一层归 root 所有。副本本身检查 root 所有权、模式位和当前进程写权限，拒绝共享 inode、链接和目录内跨卷。只读基线不证明来源可信、旧句柄已失效、ACL 安全或其它客户端都受限。必须用独立新副本，保留原始输入。
- 先用 SpinLab 对已完成的 V2 快照执行原生恢复，目标为新空位置。在首次打开恢复库前比对清单、恢复标记、数据库和文件字节。之后仍需在 SpinLab 验证样品、记录和依赖。不同卷可能同盘，外部规则等不随库恢复。工具不判断是否最新或是否异机留存，不认证清单。
- 返回 0 仅代表所选核对项匹配。缺项标未核验。失败、额外文件、旧恢复标记冲突或无法读取时保留输入并复查。结果不能授权清理、切库或撤销旧保护。没有常驻程序、第二份资产索引或定时扫描。

## 权限对账（只读）

`permissions status` 从标准输入读取本机策略工具 `guard.py audit` 的 JSON 输出。用 `permissions diff` 只列不一致的配置和仅被删除命令规则覆盖的范围。示例中的 GUARD 指向本机可信的 data-guard/guard.py，旧版没有 audit 时不要使用旧报告代替。

```sh
/usr/bin/python3 -IB "$GUARD" audit | .build/machost permissions status
/usr/bin/python3 -IB "$GUARD" audit | .build/machost permissions diff
```

策略和项目目录仅由本机工具维护，MacHost 不加载外部代码，不调用安装、回滚或客户端。报告含 data 和 config 的位置数、deletionOnly 标签数组和 clients 对象。shell、codex、codex-api、claude、swift 各项为 match（与生成配置相同）、missing（未找到）或 drift（配置不同）。仅以本机正式安装位置生成的报告判断配置，开发工作树的路径会不同。

返回 0 表示成功显示，缺项、无效输入或超过 256 KiB 返回 64。计数是配置项，不代表已加载、全机唯一或完成运行时验收。未登记的插件、桌面和其他客户入口不在覆盖声明内。报告可能包含本机路径，只在本机查看。

## 文件保护测试与部署

使用 Python 3.11 以上版本，在 PATH 中提供 Codex CLI。从没有嵌套沙箱的普通终端运行以下测试。测试使用临时配置和真实 macOS 沙箱。

```sh
python3 -B data-guard/test_guard.py
```

把个人清单保存在私有的 `~/dotfiles/data-guard/paths.json`，该目录和运行文件都应受写保护。不要将清单放进项目。data 和 config 指定只读数据和配置，remove 和 removeSettings 指定额外禁止删除的路径与设置键。可选的 worktreePrefix 只用于允许删除编号工作树中的临时文件。SpinLab 适配器会检查实际资料库是否在保护范围内。

在已审查的版本上执行以下命令。部署只更新两个运行文件，保留清单、客户端设置和现有入口。首次安装客户端或修改其设置是单独的操作。

```sh
make install-guard
GUARD="$HOME/dotfiles/data-guard/guard.py"
"$GUARD" audit | .build/machost permissions diff
```

启动器依赖外层沙箱，可能关闭客户端自身的权限提示。`guard.py install` 和 `rollback` 会改动用户配置。删除命令检查只覆盖部分 shell 语法，不能取代沙箱。构建和测试不会安装特权服务。服务能够关机，压力测试仅限一次性来宾。

## 文件保护页与验收

- 文件保护页按价值分级，独立于 data-guard 的技术规则。私有清单放在 `~/Library/Application Support/MacHost/file-protection.json`，示例为 `{"primary":["~/Example/originals"],"recovery":["~/Example/backups"],"rules":[]}`。依次为一级科研数据、二级备份、二级科研规则。路径重复时优先保留前一类。清单缺失、无效、为空或超过 128 项时不显示已启用。关注项不计入统计。
- 页面激活、前台每分钟和按 ⌘R 时检查。运行 `.build/machost file-protection` 可查看同一清单的本次结果，追加绝对路径可单独检查。全部通过返回 0，未通过或无法核验返回 75。检查只读，不更改权限、启用沙箱或请求认证。
- 「文件保护 · 已启用」仅指清单所有目标在检查时符合系统封存权限基线。要求 root 持有目标和上层目录，目录禁止组和其他用户写入（上层允许粘滞目录），普通文件无写位，另查当前进程可读、目录可进入及写权限。仅对通过上层检查的本地目标递归检查元数据，不读取文件内容。ACL、链接、云占位、跨设备子树或每项超出 5 万节点或 128 层预算均不通过。快照无法验证历史写句柄、独立备份、AI 客户端或 Finder 的 Touch ID 行为。活跃目录可由 AI 沙箱限制同时保持未封存。
- 用户明确选择两份静止的本地目录并主动发起后，复用编译进应用的 spinlab.py 的 batch()（与 --batch 共用，120 秒超时）只读核验，分别显示结果和限制。清单与权限均不能证明已封存。
- 用 make test 验收合成样本、默认页面、双向切换与离屏页面，截图位于 .build/file-protection.png。验收不涉及真实科研数据、系统授权或前台交互。

## 资源管理

在「资源管理」按技能、来源或路径搜索，展开查看共享入口、安装记录与目标。按解析路径归并共享引用。独立副本的正文、附属文件、相对目录及链接文本相同，不代表可跨宿主删除。仅「核对 Codex」会启动本地 Codex app-server 查询当前用户目录的启用项，包含系统项。其他客户端未核实，单个客户端未超限也不表示全局达标。

应用与 `skill-catalog` 共用下方检查器。默认读取 `~/dotfiles/machost/resources.json`，成功后将可重建的快照写到 `~/Library/Caches/MacHost/skill-catalog.json`。可选绝对路径参数用于无缓存检查。`clients` 按范围标签指定 `kind`（claude 或 gemini）和 `settings` 路径。页面打开期间监听文件变化，系统限制递归监听时提示手动刷新。每次更新复核元数据，复用未变目录清单和文件摘要，策略变更或缓存损坏可在普通刷新时重建。设置了退役关键词时重新检查正文。

### 按需恢复个人技能引用

在可信私有策略中添加 `"links":{"personal/demo":["shared","claude"]}`，其中 personal 是 sources 中的正本父目录，shared 和 claude 是 roots 中已有的真实目录。每项以目录名匹配。先运行 `skill-catalog` 检查 alerts，再显式运行 `skill-links`。两个命令均可传入可信配置的绝对路径。后者只创建缺失的目录链接，遇到占位文件、错误目标或断链时拒绝替换。创建期间出现错误可能已部分完成，重新核对后可重试。日常巡检和界面不会主动建链或删除文件。可用 `"absent":["shared/old"]` 监测特定入口重新出现，不影响其他客户端的同名技能。

## 资源归属检查

在本机用私有 JSON 指定检查范围。按需运行，不启动服务，不执行技能，不删除文件。输出包含本机路径，保留在本机。使用新的输出文件，避免覆盖上次成功结果。

```sh
python3 -I -B Sources/resources.py policy.json > first.json
python3 -I -B Sources/resources.py policy.json first.json > second.json
```

```json
{
  "roots": {"shared": "~/example/skills"},
  "sources": {"personal": "~/example/source"},
  "retired": ["former"],
  "tools": {"former": {"source": "~/example/source", "runtime": "~/example/bin/former"}}
}
```

- 只使用可信的本地策略和目录。路径为绝对路径或以 ~ 开头。roots 检查一级非隐藏目录和链接中的 SKILL.md，隐藏的系统目录要单列。containers 指定另查的容器（如 shared/synced），synced 扫描容器下各账户。plugins 扫描 市场/包/版本/skills，packages 扫描 包/skills，跳过包层链接和隐藏项。缓存只记录文件，不证明已启用。未检查项目内技能、市场目录、客户端实际加载顺序和运行中的旧会话。
- records 给出入口与最终路径。sources 按路径归类，未知保留 unknown。可选 lock 读取 skills 下各名称的 source 作为线索。名称取简单的前置 name 字段或目录名。conflict 表示同名正文哈希不同，可能来自内置版本差异。只比较 SKILL.md，不证明辅助脚本一致。alerts 标出断链、退役入口、疑似引用和遗留组件。mentions 保留正文中的其他同词命中，均需结合行号判断。只搜现役入口正文，不分析间接调用。
- tools 按名称列出角色和路径。目录只查存在性，文件比较 SHA-256。退役工具保留 source 和 archive，其他仍存在的角色提示复核。核对独有修改与恢复路径后再另行决定如何处置。
- 每次最多枚举 4096 项，单个入口文件 1 MiB，资源内容含同正文副本的附件合计 32 MiB。退出 0 表示完成指定检查，仍须看 alerts。退出 2 表示检查不完整，查看 errors。仅用同一策略下完整的上次输出比较 added、changed 和 removed。中断后丢弃未完成的输出，沿用上次成功记录重跑。扫描期间文件也可能变化，结果只代表本次观察。

## 退役独立工具

仅用于已停用、无人写入且已逐项审阅的小目录。先用资源归属检查核对入口、共享依赖和指令。按需用下列命令在指定目录查找 GitHub HTTPS 或 SSH 克隆。只匹配普通 .git/config，不跟随目录链接，结果不会直接用于删除。

```sh
python3 -I -B Sources/retire.py discover owner/project ~/projects
```

私有输入文件示例为 `{"repository":"owner/project","roots":{"source":"~/projects/tool","runtime":"~/.local/share/tool"}}`。每个标签对应归档内一个目录。根目录必须位于主目录内至少两层，不能相互包含。最多 5 万项、256 MiB。备份包含隐藏文件、忽略项和本地 Git 历史。先排除凭据、私人对话、共享目录、活跃工作树、云占位文件及依赖 ACL 或扩展属性的数据。程序不判断文件归属，不能自动脱敏。仅处理可信、静止的目录。

```sh
python3 -I -B Sources/retire.py plan scope.json
python3 -I -B Sources/retire.py backup scope.json --approve "$APPROVAL"
python3 -I -B Sources/retire.py remove scope.json --approve "$APPROVAL"
```

审阅完整路径、内容和目标私有仓库后使用本次 plan 的 approval 值。backup 用已登录的 gh 上传到该私有仓库的专用 Release。remove 也会确保已备份，同一计划复用同一版本。两步都会重新下载 snapshot.tar，校验完整摘要与每个成员的路径、类型、内容、权限位或链接目标。任何差异都会中止。需要恢复时从对应 Release 下载并核对 SHA-256，再解包到空目录。时间戳、ACL 和扩展属性不在恢复范围内。

删除前在原目录旁暂存并重新检查，逐项删除，最后检查原路径。多个目录的删除不具备事务性。中断后先核对终端记录的 .retire- 暂存路径和已下载验证的 Release，按需恢复缺失项。不要对残缺目录直接重新批准。完成后重新查找副本和入口。归档仓库须另行决定。

### 技能清单与增量复查

给上述命令加 `--catalog` 会按解析后的路径合并共享入口，保留不同路径的独立副本和同名差异。结果中的 definitions 包含内置和插件文件。skills 保留每项入口、来源、停用证据及冲突。旧 keep 字段仅兼容读取，已不参与判断。clients 以目录标签关联设置，例如 `{"items":{"kind":"gemini","settings":"~/example/config.json"}}`，支持 gemini 的插件开关和 claude 的插件及技能停用项。每次只提取相应开关，不保存设置正文。

提供上次完整的同策略清单可在重启后复用目录名和文件摘要。比较设备、文件号、长度、修改和状态变更时间。目录变化只重新列举相关目录。reads 和 listings 分别表示本次读取的资源正文数与目录列举数。带有 retired 关键词的历史审计会重查正文。只信任自己的本地清单，策略变更或基线损坏时重新建一次。清单不能用于授权删除。

`--catalog --codex` 显式启动本机 Homebrew Codex 的 app-server，查询主目录作用域的 skills/list，不启动模型任务。也可以用 `--catalog --codex-list FILE` 传入同一接口的 result。enabled 包含系统技能和清单外返回项。同名不同路径分别计数。附件超出预算或无法读取时保留清单，并在 unchecked、对应行和 alerts 报告未完成比对。启用数仅表示已验证客户端的下限，其他客户端、项目作用域和远程注入未核实时 complete 仍为 false。停用插件、删除缓存和撤销技能是不同操作。必须核对所属安装器、独有文件和恢复方式后再决定是否退役。
