# 自动运行一次 Tart 压力验收

普通终端能运行 Tart 时，受限开发会话仍可能在图形服务初始化时退出。用户可以在自己的图形登录会话明确登记一个固定的压力验收任务。安装和实际请求是两步独立操作。无需管理员权限，不修改桌面守护、主机保护服务或其他启动项。登录时只检查是否有新请求，平时没有常驻轮询进程。

## 授权范围

- 用户在可信终端核对并安装一个 LaunchAgent。配置固定工作程序、Tart 路径和摘要、只读模板和配置摘要、外置盘路径、验收脚本和二进制摘要。工作程序来自登记时的快照。不会从当前工作区导入更新，也不接收命令行、环境变量、网络或任意文件路径。
- 每次请求是一个随机的 32 位十六进制编号。请求必须在 90 秒内被领取。只处理普通文件，拒绝符号链接、过期记录和重复提交。只在本机记录编号、结果和有限日志。相同用户的其他进程也可以请求这项任务。同一账户可写文件和修改自身登录项，无法提供对该账户的强制安全隔离。
- 每次执行核对工具和模板配置，将核对过的验收材料写到本次私有目录。不会对整张磁盘镜像计算摘要。仅使用可信的只读模板，保持 T7 连接。VM 上限 2 个虚拟 CPU、4 GiB 内存，副本上限 60 GB，外盘需另留 30 GB，主机启动前须有超过 45 GB 可用。来宾独立写入最多 3.5 GiB，没有对外网络、共享剪贴板或可写共享目录。主机虚拟化服务开销和 swap 仍占用主机资源。
- 每次明确提交只尝试一次。并发上限一台，本执行器每小时最多启动两次验收，每份日志上限 128 KiB，保留 32 份后拒绝新任务，需由用户检查归档。上限以本地记录为依据。30 分钟超时后请求退出，再给 15 秒。强制中止、断电或拔盘可能遗留临时副本，先检查，禁止盲目重跑。
- 启动阶段区分代理无响应、代理已就绪但共享不可读、入口可读。首次等待预算 240 秒，第二次 420 秒，末次探测可另耗约 10 秒。只有完整通过[第二阶段验收](stage2.md)且发布摘要匹配才会记录 passed。代理不响应不等于来宾启动失败。

## 只更新 Guardian 的可选模式

默认登记固定所有程序。需要重复验收 Guardian 时，单独使用 `--rolling`。这项授权允许同一用户下的进程把新的 arm64 可执行文件交给一次性来宾并在来宾内以 root 运行。宿主只校验、复制候选，仍然只启动固定的验收程序。摘要绑定本次字节，不能证明候选来源可信。仅在信任本机账户且模板中没有敏感数据时启用。禁止把来宾测试成功当成宿主安装授权。

此模式在 `~/Library/Application Support/MacHost/TartBuilds/` 单独准备，不修改原有 Tart 目录。两个模式使用同一个登录项名称，不能同时启用。已有长期登记时先保持现状，不能直接覆盖。可复用的范围仅为 Guardian 更新。machost 和 isolation 仍使用登记时的独立程序，工作区新测试需单独运行。更换辅助程序、验收脚本、启动配置、Tart 或模板时须重新核对相应登记。

在仓库根目录准备一次，BINARIES 只需要独立签名的 machost 和 isolation。核对输出的登记摘要及固定材料后，用户在普通终端选择下方临时会话或长期登记中的一种。登记不会提交测试。

```sh
/usr/bin/python3 -I -B Runner/control.py --rolling prepare --binaries "$BINARIES" --tart "$TART_BINARY" --template "$READ_ONLY_VM_DIR" --scratch "$EXTERNAL_MOUNT"
# 临时会话
/usr/bin/python3 -I -B -u Runner/control.py --rolling session "$APPROVED_SHA256"
# 或长期登记
/bin/sh Runner/enable.sh --rolling "$APPROVED_SHA256"
```

每次先运行项目测试并构建候选。提交命令只能读取仓库固定位置的 .build/guardian，不接受调用者指定的程序路径。请求为 32 字节编号、32 字节 SHA-256 和最多 8,000,000 字节的候选快照，原子投递。代理先核对格式和摘要，再把快照写入本次私有目录。原有架构、部署目标、只读模板、外盘预算、关机和重启核验继续生效。提交后重新编译不改变本次测试对象。

```sh
make test
/usr/bin/python3 -I -B Runner/control.py --rolling submit
/usr/bin/python3 -I -B Runner/control.py --rolling status
```

提交回执与最终结果的 request 和 release 必须逐项相等，且状态为 passed。release 绑定 Guardian 和固定启动配置，区别于登记摘要。失败、超时、编号不符、只有预检结果或旧记录都不得用于部署。工作区验收脚本或启动配置与登记不符时，提交命令直接拒绝。登记的任务只跑压力验收，不含定向终止。后者见[第二阶段](stage2.md#归因与定向终止)。

## 固定版本首次登记

在仓库根目录执行。准备命令只创建未启用的本地副本。使用独立且已验证的 arm64 程序目录，含 machost、isolation 和 guardian 三个常规文件。不要把 App 内的可执行文件当作已独立签名的命令行工具。所有路径取自本机，勿提交个人配置。

```sh
/usr/bin/python3 -I -B Runner/control.py prepare --binaries "$BINARIES" --tart "$TART_BINARY" --template "$READ_ONLY_VM_DIR" --scratch "$EXTERNAL_MOUNT"
```

## 首选临时会话

核对生成的配置和打印的 SHA-256。在普通终端运行下列命令即可，不安装登录项。保持该窗口开启，由开发会话提交请求和收取日志。临时入口最多接单一小时，按 Ctrl-C 停止接单。正在执行的验收仍按原有期限结束和清理。重启会话拒绝遗留请求，不会自行重放。使用期间不要切换工作区版本。关闭再启动时复用同一条命令。

```sh
/usr/bin/python3 -I -B -u Runner/control.py session "$APPROVED_SHA256"
```

## 可选的长期登记

仅在明确需要跨登录使用时，由用户在普通终端执行以下命令，只登记一个同名用户任务，不覆盖已有文件。不要同时运行两种入口。新配置、替换验收程序或更换 Tart 需要重新核对授权。

```sh
/bin/sh Runner/enable.sh "$APPROVED_SHA256"
```

配置及记录位于 `~/Library/Application Support/MacHost/Tart/`。任务位于 `~/Library/LaunchAgents/local.machost.tart-pressure.plist`。如 macOS 阻止后台启动或访问移动磁盘，保留错误，检查该项授权。无需关闭沙箱或授予完全磁盘访问权限。

## 提交与核验

```sh
/usr/bin/python3 -I -B Runner/control.py submit
/usr/bin/python3 -I -B Runner/control.py status
```

按 submit 打印的编号检查 status 的 request 字段。日志文件名为该编号加 `.log`。只接受本次编号对应的 passed。提交成功只代表本地请求已写入。ready 只说明曾加载，不能证明当前正在运行。如果没有被领取，先检查任务状态和触发条件。不得把历史结果当成本轮通过。

空闲时暂停该任务并卸载当前会话的作业，保留材料与日志。

```sh
/bin/launchctl disable "gui/$(id -u)/local.machost.tart-pressure"
/bin/launchctl bootout "gui/$(id -u)/local.machost.tart-pressure"
```
