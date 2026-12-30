# Zpi ACP SDK 与本地插件

实验性接口，目标环境为 Zig 0.17.0、ACP v1 和 Zpi Worker v1。`acp_sdk` 负责 Agent 侧协议，Zpi 适配器负责会话与事件映射，Worker 负责本地扩展。三个接口独立演进。编辑器始终连接一个 Zpi 进程。用户可以组合多个本地插件，升级或替换插件无需重新链接 Zpi。

## 使用方式

在源码目录执行 `zig build install acp-example`，然后给编辑器配置以下命令。工作目录要与客户端请求的工作区一致。

```sh
zpi --mode acp --plugin /absolute/path/to/zig-out/plugins/acp-example
```

发送 `/plugin:acp-example:info` 即可查看插件会话和客户端声明的带 ID 计划更新能力。再传一个 `--plugin PATH` 可同时使用 Memory 等现有插件。删除该参数并重启进程即可移除相应插件。

## 组件与信任边界

| 组件 | 职责 |
| --- | --- |
| [acp_sdk](../../packages/zpi-acp-sdk/root.zig) | 仅依赖 Zig 标准库，处理分帧、初始化、客户端能力、消息分类与发送 |
| [zpi_plugin_worker](../../packages/zpi-plugin-sdk/zig/worker.zig) | `plugin.serve` 在插件进程内处理 Worker 握手、会话校验和短时同步命令，编译产物无需链接 Harness |
| [acp_sdk.schema](../../packages/zpi-acp-sdk/schema.zig) | 定义消息块、工具调用、停止原因、配置、计划和用量的传输类型 |
| [acp_sdk.permissions](../../packages/zpi-acp-sdk/permissions.zig) | 以请求 ID 关联审批，只接受本次提供的选项 |
| [acp](../../src/protocol/acp.zig) | CLI 和嵌入式宿主共用 `serve`。将协议请求映射到会话、命令、工具与审批，独占编辑器的标准输出 |
| [Harness](../../src/runtime/harness.zig) | 拥有插件目录、会话、模型、执行策略、工具选择、审计和沙箱 |
| [Worker](zpi-plugin-protocol.md) | 本地可执行文件或 JS/TS 插件。每个插件使用独立进程和私有 JSONL 管道，通过[现有插件契约](zpi-plugin-contract.md)注册命令、工具和观察器 |

- ACP 只接受启动者显式传入的本地 Worker 清单或目录。忽略用户设置的 `plugins`，不扫描项目，不接受客户端提供的插件路径。相对路径以启动目录为准。继续拒绝 `--unattended`、pi 扩展或实验性原生 ABI 与 Worker 的冲突组合。
- 选中插件意味着允许运行本地代码。启动前检查清单、`extension.load`、`process.exec` 和安全模式所需的隔离。兼容模式下进程可有直接副作用。仅加载可信插件和接受可信客户端连接。客户端发送的文本可触发这些命令。
- 插件不能写入 ACP 流、替换握手、注册审批处理程序或获得模型凭据。工具走原有名称、参数校验、选择、授权与审计。`--no-tools` 仍允许本地命令。Plan 模式下禁止 ACP 触发插件命令，工具仍由只读策略筛选。模式切换无法撤销插件已产生的副作用，也不会关闭已授权的生命周期观察器。
- 高级宿主可以使用 `acp.serve(h, interrupt, reader, writer, options)`，自定义 `agent_name`、`permissions`（默认 `.client`、仅一次 `.once_only`、拒绝询问 `.deny`）和 `permission_timeout_ms`（默认 300000，0 直接拒绝）。这些权限选项只收紧交互审批。

嵌入式宿主创建 Harness 时传入 `.plugin_paths`、`.external_plugin_sessions = true` 与 `.cancel_token = interrupt.cancel()`。使用插件时，适配器会检查会话由宿主管理，避免在握手前打开占位会话。

## 会话、命令和取消

1. 启动时完成清单和目录校验，可复用缓存按需启动进程。初始化与建立会话分离。只有 `session/new` 或 `session/load` 建立真实会话后才打开插件会话并注入受限上下文。插件看到独立的随机 ID 与工作目录，无法得到 ACP 的持久化路径作为 ID。
2. 会话切换先校验请求。无效请求保留旧会话。成功切换按逆序关闭旧作用域，再按加载顺序打开新作用域，原因分别为 `new` 或 `resume`。即使使用 `--no-session`，每次新建也分配新 ID。退出时取消回合并等待清理，关闭已打开的作用域，销毁 Worker。
3. 通过 `available_commands_update` 发送存活插件的命令名 `plugin:<id>:<name>` 和原始描述。客户端用 `/plugin:<id>:<name> [args]` 调用。该前缀保留给本地分派。无插件、名称无效、拒绝、超限或故障时都只返回本地结果，参数不会交给模型、模板或 MCP。
4. 命令在提示工作线程运行，经过 Harness 的授权和审计。参数上限 8 KiB，结果上限 50 KiB。纯文本结果通过 `agent_message_chunk` 返回，不存入模型对话。命令不触发等待审批的 MCP 启动。取消通过同一令牌传递，最终结果为 `cancelled`。无法排空或崩溃的 Worker 被隔离，刷新命令列表，其他插件仍可用。
5. 协商可选 Worker 能力 `acp_context`。仅协商成功且来自 ACP 的 `command_execute` 携带只读 `payload.acp`，包含布尔值 `readTextFile`、`writeTextFile`、`terminal` 和 `planUpdates`。字段只反映客户端声明，缺少声明无法推断客户端实际 UI 功能。旧 Worker、普通 TUI 调用和工具请求保持原有帧结构。

[Zig 示例](../../examples/zpi-acp-plugin.zig)使用 `zpi_plugin_worker.serve`。同步回调需要尽快返回。宿主能取消等待并隔离超时进程，同步助手无法在回调内部抢占执行。需要异步取消、工具或钩子时使用完整 Worker 协议或 JS/TS SDK。支持进度的 Worker 首次上报时，适配器打开 `tool_call` 卡片，后续 `tool_call_update` 复用同一 ID。正常结束后标为 `completed`，取消或失败时标为 `failed`。取消后停止转发进度，提示回合返回 `cancelled`。没有进度的命令只显示最终文本。

参考 [ACP v1 Schema](https://github.com/agentclientprotocol/agent-client-protocol/blob/schema-v1.39.1/schema/v1/schema.json) 与 [初始化规范](https://agentclientprotocol.com/protocol/v1/initialization)。

## 连接与消息

每个对端独占一个 `Connection`。宿主提供分配器、`std.Io`、输出 `*std.Io.Writer` 和 `Agent` 信息。输入可选用以下两种方式。

- `serve(reader, handler)` 接受 `*std.Io.Reader`，读取以 LF 或 CRLF 结束的 JSON。跳过空行，EOF 时丢弃没有换行符的残帧。每条输出都单独换行并 flush。
- `dispatch(frame, handler)` 为已分帧的传输处理一条完整消息。宿主负责帧边界和连接关闭。

单条输入最多 1 MiB，JSON 扫描最多 8192 个 token，最大嵌套深度 32。超长帧返回 `-32001`，流式入口丢弃到下个换行符再继续。非法 UTF-8、过深或无法解析的 JSON 返回 `-32700`。消息 ID 的数字文本保留原始精度。传输写入失败后连接停止接受新写入，避免把后续数据追加到损坏的帧上。

SDK 要求 JSON-RPC 2.0。`initialize` 初次成功前的普通请求返回 `-32002`，版本缺失、非整数或超出 uint16 时返回 `-32602`，重复初始化返回 `-32600`。收到合法版本时回复自身支持的 v1，客户端决定是否继续。握手后 `Connection.client` 记录 `fs.readTextFile`、`fs.writeTextFile`、`terminal` 和 `plan`。缺失、类型错误和未知能力不启用扩展操作。

`handler.onMessage(conn, message)` 接收请求、通知或响应。请求携带 ID、方法枚举、原始方法名和参数。`id: null` 仍是请求，省略 ID 才是通知。无 ID 的初始化和会话创建不执行且不回复。适配器接受 `session/cancel` 通知。响应必须带 ID，并且只含 `result` 与 `error` 中的一项。宿主使用 `respond`、`rpcError`、`notify`、`update` 和 `request` 发送消息。Zpi 对未知请求返回 `-32601`，对未知通知不回复。

### 提示内容、计划与用量

- 基础输入支持 `text` 和 `resource_link`。按原顺序用换行拼接，资源链接用单行 JSON 保留名称和 URI，不自动打开文件或访问网络。名称中的命令和 Git 引用不执行。实际读取仍须通过工具授权。内嵌资源、音频和图片不在当前能力声明中。
- 内置 `todo` 成功后，仅在可见清单改变时发送完整快照。条目优先级默认为 `medium`，取消项从清单移除。客户端未声明 `plan` 或传入 `null` 时发送 `plan`，清空时发空列表。声明 `plan: {}` 时发送带固定会话内 ID 的 `plan_update`，清空时发 `plan_removed`。Worker 的 `planUpdates` 仅描述后两种操作。展示清单不会切换模式或授予执行权限。
- 模型请求按实际服务模型计价。`usage_update.cost` 是本次会话的累计费用，包含已知的子代理和压缩费用。重载和模型切换不重算历史请求。新会话清零，历史会话恢复或存在未知定价时省略费用。`used` 仍表示上下文占用。单轮用量从旧的 `result.usage` 移到 `result._meta["zpiagent.com/usage"]`，需要兼容旧版的客户端可回读旧字段。

### 生命周期和并发

- 每个连接由单一读取者串行派发。回调内借用的 ID、参数、响应和文本仅在本次调用期间有效。跨线程或延迟使用前必须复制。
- 写入按完整帧互斥。多线程发送须提供线程安全的分配器。宿主必须保证输出流、Agent 字符串和回调上下文有效到所有工作线程结束。
- Zpi 适配器独占一个空闲的 Harness 和与其取消令牌关联的 Interrupt。每个连接同时只允许一个活动会话和一个主提示回合。长回合在工作线程中运行，读取者仍能处理取消与审批。
- EOF 或读取失败时，适配器触发取消、唤醒审批等待者、等待主回合及后台子代理退出，释放会话 ID 和待处理 MCP 数据，恢复原事件接收器。调用者随后先释放 Harness，再释放 Interrupt。传输阻塞和外部回调必须由宿主提供可终止的实现。

## 会话内重载

本地 `/plan`、`/thinking`、`/model` 变更以及 `session/set_mode` 均同步完整 `config_option_update`。`session/set_config_option` 直接返回完整列表。模式切换同时发布 `current_mode_update` 以兼容旧客户端。

客户端可在两轮之间通过 `session/prompt` 发送 `/reload`、`/reload models` 或 `/reload status`。这些命令在本地执行，未知参数返回用法。状态查询不读盘。重载成功后，适配器通过 `config_option_update` 同步可选模型和当前思考等级。如果模型列表无法重新生成，回复会说明当前模型已经更新。加载当前模型失败时保留旧配置。详见[配置生效范围](../settings.md#reload-the-current-model)。

`/reload` 不重新读取插件清单、重启进程或替换插件会话。宿主调用 `Harness.reloadModels()` 前需等待主回合退出。模型名称和状态摘要中的切片借用到下次模型变更或会话替换。后台任务使用 `snapshotModelConfig()` 保留原有配置，结束时须调用一次 `deinit()`。宿主不得在 `acp.serve` 运行期间从其他线程直接修改 Harness。

## 审批与兼容性

Zpi 延续 `session/new`、`session/load`、`session/set_mode`、`session/set_config_option`、`session/prompt`、`session/cancel`、`session/update` 与 `session/request_permission`。会话模式支持 `default`、`plan`（提供基于审批的 `exit_plan` 工具）和 `read-only`（只读工具集 + 沙箱收窄 + 拦截写宿主的本地命令），模型、思考等级和模式配置继续由 Harness 执行。CLI 可通过 `zpi --mode acp --permission-mode <interactive|once-only|deny>` 直接映射 `acp.Options.permissions`：`once-only` 禁止会话级 `allow_always` 授权，`deny` 禁用交互式审批、计划审批和一次性沙箱外提权，并在首次拒绝或边界违规时 fail-stop 返回 `stopReason: "refusal"`。

1. 注册表最多保存 32 个并发审批。调用方负责互斥、超时、唤醒和注销。请求 ID 在同一连接内不得复用。每次新建或恢复会话推进序号，包括重新加载相同的持久化文件。请求和选项必须在注销前保持有效。每个请求有 1 至 32 个非空且唯一的选项 ID。
2. 只有匹配请求 ID 且在该请求中明确提供的选项 ID 才可授权。决定取自已注册选项的 kind。对端不能通过选择一个名为 `allow_always` 的字符串自行扩大授权。计划审批（`ExitPlanMode`）仅接受 `plan_approve` / `plan_reject`，不接受能力审批 ID。重复或迟到响应不改变决定。
3. 标准 JSON-RPC 结果和旧式 `session/request_permission` 回复均要求精确匹配。拒绝、无效结果、超时、取消、会话切换和 EOF 都不能创建授权。
4. 自定义审批选项仅影响需要询问的操作。已有显式拒绝、沙箱和 [unattended 约束](../security.md) 仍生效。一次性沙箱外执行不接受会话授权。

## 验收

- `zig test packages/zpi-plugin-sdk/zig/worker.zig` 独立验证 Worker 协商与旧宿主兼容性。
- `zig test packages/zpi-acp-sdk/root.zig` 独立验证协议、分帧、请求关联和并发取消。
- `zig build test -Ddebug` 验证 SDK、运行时适配器和插件协商。用 `zig build acp-example` 构建示例。
- `python3 tests/integration/test-acp.py ./zig-out/bin/zpi` 与 `test-acp-controls.py` 验证已有客户端的初始化、会话、模式、流式事件、工具、权限和取消路径。
- `python3 tests/integration/test-acp-plugins.py ./zig-out/bin/zpi ./zig-out/plugins/acp-example` 验证显式加载、多插件、冷启动与缓存加载、命令隔离、会话切换、取消、故障和退出。
- `zig build -Dtui=none` 保持可用。SDK 不增加运行时依赖。

## 待设计项

[#8](https://github.com/syuchua/zpi/issues/8) / [#9](https://github.com/syuchua/zpi/pull/9) 的核心能力与安全加固（`read-only` 模式、`exit_plan` 计划审批、`ZPI_MODELS_JSON` 内联 Provider 注入、`--permission-mode <interactive|once-only|deny>` 及端点-凭据绑定加固）均已在保留现有 `--unattended` 严格契约的前提下合入。首版仍不提供网络监听、通用客户端、自动批准、远程代码加载或任意自定义执行模式。
