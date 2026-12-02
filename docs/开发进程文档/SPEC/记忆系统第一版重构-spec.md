# 记忆系统第一版重构

> 状态：设计草案，尚未实现、未运行验收，待非作者开发者审核。本文按仓库 SPEC 模板编写；产品依据为[记忆系统更新需求](../需求说明（PRD）/记忆系统更新需求.md)。文中“新增”“调整”为拟实施方案，不表示当前代码已经具备该能力。
>
> 源码核对基线：`4bf1897acd34bfd399fc498ee3f68b81789521a3`。基准仓库 `E:\WorkSpace\chat-memory-benchmark` 的核对版本为 `7a917c2f29fcff1bc596d78390b92e3341decdfe`，正式实验还须记录工作区差异、数据摘要与模型配置。本轮仅编写文档，不改业务代码、不操作线上数据。
>
> 功能交付后随交付 PR 归档到 `docs/归档/SPEC/` 并修正引用。质量与性能的数值门槛见“验收执行与待确认项”，未经确认不得宣称全面完成验收。

## 用户故事

1. 作为聊天用户，我希望再次谈到之前的事情时，天依能理解我与她当时的完整对话，以便延续话题和承诺。
2. 作为聊天用户，我希望连续发送的消息、天依分句发出的回复被作为同一轮理解，不必使用“请记住”才能保存内容。
3. 作为用户，我希望提到歌词或漫步细节时，天依能关联对应歌曲或旅行，并按问题回答概览、细节或完整经历。
4. 作为用户，我希望普通谈歌不会无故触发演唱，明确点歌时只能选择真实可唱的歌曲和唱段。
5. 作为通话用户，我希望电话中能够回忆此前已有的信息；第一版不要求本次通话产生新的长期记忆。
6. 作为动态用户，我希望天依能记得动态与评论中的互动，同时不把其他人的私有内容带入我的对话。
7. 作为既有用户，我希望更新后画像、有效旧记忆及导入导出继续可用，而不是重新开始积累。
8. 作为维护者，我希望用稳定的小接口调用记忆能力，能够定位写入和检索失败，并验证新方案的质量、成本和延迟。

## 验收标准

以下是行为验收，不要求每条单独对应一个测试文件。检索算法用固定语料和真实检索验证；提交、权限、轮次和故障行为可使用确定性依赖隔离外部模型波动。模型回答使用相同数据、回复模型及评分规则进行比较，不能以模拟返回值证明检索质量。

| 编号 | 状态与输入 | 预期输出 |
| --- | --- | --- |
| A01 | 普通聊天中用户连续说“周五答辩”“帮我检查讲稿”，天依一次回复分两条正式记录：“好”“到时候一起检查” | 同一轮形成一个对象和用户侧、天依侧两个内容节点；context 模式任一侧命中返回四条原始记录的有序内容及说话者；双方独立命中保留依据，select 后只占一个材料单元 |
| A02 | 天依主动说“今天路过一家花店”，此前用户谈过论文 | 主动发言独立索引，命中不携带论文输入；不得凭相邻顺序配成一轮 |
| A03 | 用户说“请记住我周五答辩”，之后重发同一来源身份的写入请求 | 先保存原始消息，随所属轮次结束统一形成记忆，不生成额外事实条目、不调用专门意图识别；重试不重复，相同身份但内容冲突明确失败 |
| A04 | 用户输入已正式保存，生成被取消；另一场景中天依前两句已写正式记录，第三句仅为草稿 | 用户输入保留；前两句组成该轮天依侧内容节点，第三句不入库；每条消息到达和回复分句期间不调用 `write`，轮次结束或中断后统一写入；无正式回复只生成用户侧；失败恢复以相同轮次重试且不重复，调用方不提供版本号。该保证表示正式记录成立，不宣称客户端已收到或播放 |
| A05 | 对空库查询；对含同义描述和罕见歌名的固定语料查询 | 空库返回空结果；语义与关键词两路均可贡献候选，融合及重排可追溯；检索不先调用生成模型改写关键词 |
| A06 | 近期上下文已包含命中的完整轮次 | 不重复注入；若只含一侧，补齐另一侧且不重复已有消息 |
| A07 | 歌曲甲具有歌名、别名、歌词、简介；输入唯一歌词片段；另输入与歌名重合的普通用语 | 前者能关联歌曲甲及所需资料；后者不因词面命中强制演唱或解释歌曲。多个歌词命中不重复注入同一资料 |
| A08 | 同日两次漫步分别经过花店、书店；询问“昨天花店买了什么” | 日期按指定时区计算，命中正确活动细节，不把同日活动合并；问完整经历时按该活动顺序返回材料 |
| A09 | context 关联材料或 complete_object 漫步内容超过返回节点／token 上限；包括单节点超限与极小剩余额度 | 正常返回，不抛容量异常；按确定顺序截断并更新原文区间，标记 truncated=true、complete=false 及原因；空返回也保留截断原因，select 和回复保留不完整信息，不宣称完整、不提供续页 |
| A10 | 输入“聊聊歌曲甲”及“请唱歌曲甲副歌”；曲库只有一个可用副歌 | 前者允许不唱且不由知识命中自动触发；后者输出并执行对应歌曲与唱段。实际演唱计划与回复指令一致 |
| A11 | 明确请求歌曲乙但没有可用音频；或决策模型返回不存在的歌曲／唱段身份 | 未学会的明确请求走既有学歌行为，不伪称可唱；无效结构或伪造身份报错，不能静默改成另一首歌或“不唱” |
| A12 | 通话中问此前文字聊天里的答辩安排，并在电话中新增一个只用于本测试的事实，结束生成总结 | 通话能读取原有授权记忆；新增通话内容和总结不进入检索索引，也不从维护、导入或聊天记录回填旁路进入。工作上下文、画像更新和收尾保持原语义 |
| A13 | 动态正文“去了植物园”，用户评论“看看兰花温室”，天依回复“下次留意”，另一用户评论午饭 | 评论或回复命中返回正文、命中项和直接关联回复；正文单独命中不加载全部评论；午饭评论不因同线程自动加入 |
| A14 | 评论回复另一条评论，天依发布草稿尚未提交；多个命中共用正文 | 补直接父评论和正文，不递归遍历；草稿不可检索；公共正文只呈现一次且各作者身份保留 |
| A15 | 用户甲、乙和不同角色存在相似私有记录；动态权限被撤销 | `user_character_private` 仅匹配指定用户与角色；显式 `user_private` 可由同用户的其他角色召回，但不能被其他用户读取；旧 `private` 迁移后仍双重隔离；召回、关联扩展及截断后的结果均遵守范围，动态撤权后不能由旧索引或会话记忆池绕过检查 |
| A16 | 学会歌曲事实或同一漫步完成事件重复投递 | 保留一份角色事实／同一活动，不重复建立对象或内容节点；生成动态不代替经历正本，发布失败不撤销已成立的经历 |
| A17 | 达到维护阈值或结束聊天／通话 | 画像及上下文压缩继续按原触发和进度运行；普通聊天和新通话不再提取长期事实；原维护进度不能被索引进度替代 |
| A18 | 迁移含旧正本、仅存向量的记录、缺少轮次身份的历史、旧通话记忆的快照 | 有效记录均有迁移去向，保留可核实的原类型及来源，迁移批次不作为内容类型；不猜测轮次，不删除旧通话事实；未知归属阻止切换并列出原因；重跑不重复 |
| A19 | 索引构建中途失败或进程重启；随后按运维修复步骤重建 | 正本不丢失；失败不返回“写入成功”或“无相关记忆”；重建后查询恢复，不自动切回旧检索或只用某一路 |
| A20 | 导出新格式后导入另一实例；导入旧格式；只导入外部历史用于展示 | 新格式保留归属、来源、轮次和动态关系；旧格式明确转换；展示型历史不自动入库；外部助手不会变成天依的承诺 |
| A21 | 用户显式选择既有“从外部历史提取记忆”功能 | 保留只提取用户事实的能力及冻结候选行为，结果通过新 Memory 接口写入；该路径不复活普通聊天的自动事实提取，且过滤通话总结 |
| A22 | 在冻结数据和配置下比较旧实现、基准 QwenRAG、第一版 | 提交逐题回答、质量分项、退化案例、成本和延迟；按本节后述门槛判定，不能只凭总分或少数示例宣称通过 |
| A23 | 多条输入在预处理分别命中同一轮及互补材料，随后统一准备回复 | 预处理结果包含关联正文但不调用重排模型；准备阶段合并候选后整理，同轮只呈现一次，互补材料按最终上下文选择 |
| A24 | 持久化画像为 P1，内存副本不同；提交 P1，再提交 P2 并重复；随后再次提交 P1 | 按持久化内容比较：P1 首次为 unchanged，P2 为 updated，重复 P2 为 unchanged，最后 P1 为 updated；不调用画像模型，不需要批次标识或版本；维护失败仍复用冻结提案，空的无变更结果不清空画像 |
| A25 | 只提交一份歌曲甲结构化材料；索引中途失败后以相同材料重试；再以同标识不同内容写入；歌曲甲没有可用音频 | 写入由 Memory 单一入口处理，重试不重复建歌；失败明确报告且不以旧索引冒充成功，完成后标识查询与歌词召回使用同一份资料；同标识不同内容报冲突，调用方不需生成版本号或歌曲文本副本；资料查询仍可用但演唱能力仍为不可用，既有目录与资料调用不依赖旧 SongKnowledgeStore，旧类、原文件及其装配引用随调用方迁移移除 |
| A26 | 一轮四条原始消息、一个没有总结的漫步、一首需要多个歌词窗口的歌曲分别写入并重试 | 一轮是一个对象和两个内容节点；无总结漫步仍有对象和见闻节点；歌曲内容与检索片段分层，重试不重复；重新切片不改变对象、内容节点及关系标识 |
| A27 | 动态评论回复深层评论；另构造不存在端点、跨线程回复、自环、循环或重复关系 | 正常写入生成明确起终点的 `part_of` 和 `reply_to`；非法关系在提交前失败，重复请求不重复建边；调用方只提交业务关系描述，不传任意节点边 |
| A28 | 相同查询分别使用 `none` 和 `context`，命中聊天单侧、歌词、漫步见闻及深层动态回复 | `none` 不扩展其他内容节点；`context` 严格按规则表补材料，歌词不扩成全曲、漫步不扩成全部见闻、动态不补所有祖先或同级评论；直接命中与扩展原因可区分，search 不调用重排模型 |
| A29 | 显式指定漫步对象 complete_object 单次读取；达到容量上限；另传内容引用、歌曲对象、非空 max_candidates 或文本筛选 | 合法请求只在目标对象内读取；超限自动截断，不提供翻页，不以 complete_object 模式名保证完整；非法参数组合失败；contains 不得写入或遍历 |
| A30 | 迁移有来源／无轮次的旧资料与既有画像，导出再导入；召回后撤权或对象新增内容 | 对象、内容、来源和关系映射完整，无轮次原文仍为独立文本；画像内容及维护状态保留但不补画像版本／提交回执；重新索引不改变逻辑关系；select 不返回撤权内容，过期候选明确失败 |
| A31 | 同一语料以 max_candidates=5 和 40 召回，比较融合候选与扩展内容；再调用 select | 直接候选分别不超过 5／40；关联项不占直接候选名额但计入返回容量；两路池容量可支撑请求；search 不重排，select 按独立预算选择；非法数量报错，complete_object 不使用 Top-K |

### 验收执行与待确认项

- A01—A04、A06、A09、A12—A21、A23—A31 的确定性契约必须全部通过；既有不变行为的相关回归必须通过。A07—A11 的项目场景还须跑真实知识与曲库接口，不能只测模型提示文本。
- 基准使用现有 2.2 事实开发题、自然用记忆开发题以及经期望复核的洛天依专项题；只为演唱、完整事件、关联和迁移缺口补少量用例。固定题号、历史截止点、回复模型、随机配置和最终上下文预算。避免将同一事实的变体当作独立样本。
- 记录事实正确性、自然用记忆的想起侧和克制侧、编造、演唱误触发、完整事件覆盖，及各阶段耗时、首段回复延迟的中位数和第 95 百分位、写入与读取费用。画像和演唱决策开销单列并纳入产品总成本；评测裁判成本单列。
- A22 的待确认门槛：质量相对旧实现的可接受差值、关键分项最低值、成本与延迟的目标改善幅度。PRD 明确要求基线复核后确定，因此本草案不虚构数值。实施前先补录冻结基线与这些门槛，由负责人确认；未补录时 A22 只能报告结果，不能判为通过。原 QwenRAG 作为算法对照，不要求第一版所有分项都超过它。
- 完成固定回复模型的算法比较后，复用关键场景走天依真实回复链路。公开开发集用于研发证据，不宣称独立泛化效果；上线前做有限真实聊天检查。
- 现有可复用验证位置：`server/tests/integration/persistence/test_memory_retrieval_skill.py`、`test_memory_write_skill.py`、`test_agent_memory.py`；`server/tests/unit/agent/test_call_memory_pool.py`、`test_cognitive_maintenance.py`；`server/tests/integration/application/test_user_data_transfer.py`。修改受本次契约影响的测试时说明依据，不以旧实现的内部调用次数作为新预期。

## 模块与架构

### 当前实现与设计结论

当前并非顶层 `src/memory` 模块：`server/src/agent/skills/adapters/memory/facade.py` 的 `AgentMemory` 是角色长期记忆门面，封装召回、写入和画像；`server/src/agent/skills/facade.py` 的 `SharedSkills` 装配它。`server/src/agent/skills/memory_retrieval.py` 的 `MemoryRetrievalSkill` 提供授权检索及歌曲查询；`server/src/agent/skills/memory_write.py` 的 `MemoryWriteSkill` 另行直接访问正本和向量存储，写路径尚未完全收敛。

**保留独立 Memory 模块和 skills 调用它的设计，但收拢写入与画像兼容能力，把候选召回和候选整理拆成两个调用阶段；演唱决策仍在技能侧。** Memory 在服务端 Agent 内具有独立目录和公开接口，不新增独立进程。拟放在 `server/src/agent/memory/`，替换现有 `skills/adapters/memory/` 中长期检索与写入实现，不叠加一层永久转发门面。

保留这个模块的理由是：分块、来源身份、授权过滤、混合检索、关联补全、去重、重排与索引一致性必须由一个地方管理。删除它会把相同规则散落到聊天、通话、动态及迁移调用方。skills 不接触向量身份、BM25 分数和数据库会话。

### 模块划分

下表仅描述重构完成后的目标结构；相对目录均以 `server/src/` 为根。旧类和旧文件的去向单列在后文，不作为需要保留的独立模块。

| 目标模块及位置 | 职责 | 明确不负责 |
| --- | --- | --- |
| Memory：`agent/memory/` | 写入记忆、歌曲知识存取与身份关联、分块与索引、关联召回、候选整理、用户画像兼容；歌曲存储与画像更新器均为内部实现 | 生成回复、推断演唱意图、决定维护时机、执行世界任务 |
| 记忆技能：`agent/skills/memory_retrieval.py`、`memory_write.py` | 从受信调用身份构造写入／召回请求，预处理时召回候选，交给回复准备阶段 | 自行排序、切片、拼关联、访问底层存储、生成记忆关键词 |
| 回复编排：`agent/handlers/stimulus/chat.py`、`proactive_speech.py` 及 `agent/processing/` | 固定输入批次和轮次身份，在回复准备阶段调用候选整理接口，再协调演唱决策与回复，登记正式消息 | 自行实现索引或让 Stage 调用技能 |
| 演唱决策技能：`agent/skills/cognitive/singing_decision.py` | 根据话题、上下文和曲库候选输出演唱决定 | 从记忆文本推定音频可用、写入记忆 |
| 演唱技能：`agent/skills/expression/singing/skill.py` | 维护可唱目录、规范演唱资源身份、唱段选择和音频校验；保留学歌请求流程 | 充当公共知识库或修改歌曲知识正本 |
| 认知维护：`agent/skills/cognitive_maintenance/` | 保留维护触发、上下文压缩、冻结批次与进度，通过 Memory 画像接口生成及提交画像 | 管理新索引进度、自行实现画像更新算法、提取普通聊天和新通话的长期事实 |
| 事实接纳与行动编排：`agent/handlers/stimulus/` 及相关技能 | 校验世界事实及资料接纳条件，构造记忆输入，经记忆写入技能调用 Memory；决定接纳后的角色行动 | 独立维护歌曲知识库或复制 Memory 的存储接口 |
| 基础设施：`infrastructure/persistence/`、`models/` | SQL 存储、向量和词项索引适配、模型客户端、导入导出事务；歌曲持久化适配由 Memory 使用 | 决定本轮说什么或认定轮次 |
| 世界模块：`world/get_new_songs/`、`citywalk/`、学歌及动态生产者 | 采集、解析并提供带稳定身份与证据的事实，经 Agent 接纳链进入 Memory | 直接写记忆或歌曲知识正本、在检索中执行外部采集 |

不设置独立的“歌曲知识接纳模块”或 `SongKnowledgeStore` 公共门面。确有业务含义的接纳校验和后续行动保留在上述事实接纳流程；仅用于转发存取调用的包装不保留。

#### 现有实现迁移

| 迁移来源 | 目标位置与处理 |
| --- | --- |
| `agent/skills/knowledge/song_acceptance.py` 中的 `SongKnowledgeStore`（当前负责歌曲知识接纳、存取与查询） | 知识身份、存取和索引职责迁入 `agent/memory/`，数据库操作使用其内部持久化适配；资料查询调用方改用 `Memory.search`，写入改用 `Memory.write`。实际接纳规则与后续行动移入既有事实接纳流程；调用方迁移完成后删除旧类及该文件，不保留同名空壳 |
| `agent/skills/adapters/memory/profile_updater.py` 中的 `UserProfileUpdater`（当前生成完整画像描述） | 作为 Memory 内部画像兼容实现迁入 `agent/memory/`，由公开画像接口封装，不成为与 Memory 并列的模块 |
| `agent/skills/adapters/memory/facade.py` 中的 `AgentMemory`（当前长期记忆门面） | 调用方迁到新 Memory 接口；移除旧门面及已迁走的实现，不永久叠加转发层 |

共享数据契约放在拟新增 `server/src/domain/memory.py`，复用并演进已有 `domain/memory_record.py` 与 `memory_context.py`，不同时维护两套同义记录。新类型和目录均为本 SPEC 的拟定设计。`SharedSkills` 作为已有装配点接收基础设施资源，注入 Memory，由 Memory 内部持有画像更新器；业务调用方不能通过它查找底层存储。

```mermaid
flowchart TD
    W[正式消息与事件写入技能] -->|write| M[独立 Memory 模块]
    P[输入预处理与记忆检索技能] -->|search| M
    M --> C[带关联正文的候选集合]
    C --> T[回复准备阶段 topic planner]
    T -->|select 去重和重排| M
    T --> S[演唱决策与 SingingSkill]
    T --> R[ReplySkill 正式回复]
    U[认知维护技能] -->|生成画像提案与提交冻结画像| M
    M --> F[既有画像存储与更新器]
    M --> I[正本及向量和关键词索引]
```


### 接口规范

#### Memory 公开接口

本节规定拟新增的 `Memory` 类（`server/src/agent/memory/service.py`，负责记忆写入、召回、候选整理和画像兼容）的公共契约；数据类型拟放在同目录的 `contracts.py`。以下是待实现的设计，不表示代码库已有这些类型。接口不暴露数据库会话、向量标识或索引代际。

##### 1. 方法及参数对应关系

所有方法均为异步方法。以下签名给出完整输入和输出类型；`Optional[T]` 与 `T | None` 等价；`Literal` 表示只能取列出的字符串值，`tuple[T, ...]` 表示由零个或多个 `T` 组成的有序元组，`T | None` 表示允许缺省值。字段表未注明默认值的字段均须显式传入。

```python
async def write(
    access: MemoryAccess, memory_input: MemoryInput,
) -> MemoryWriteResult: ...

async def search(
    access: MemoryAccess, query: MemoryQuery, *,
    max_candidates: int | None = None,
    association: Literal["none", "context", "complete_object"] = "context",
) -> MemoryCandidates: ...

async def select(
    access: MemoryAccess, candidates: tuple[MemoryCandidates, ...],
    context: MemorySelectionContext, budget: MemoryBudget,
) -> SelectedMemories: ...

async def get_user_profile(access: MemoryAccess) -> UserProfileSnapshot: ...

async def propose_user_profile(
    access: MemoryAccess, history: ProfileHistory,
    current_profile: UserProfileSnapshot,
) -> ProfileProposal | None: ...

async def commit_user_profile(
    access: MemoryAccess, proposal: ProfileProposal,
) -> ProfileCommitResult: ...
```

| 方法参数 | 含义及可接受范围 | 字段定义 |
| --- | --- | --- |
| 所有方法的 `access` | 本次调用使用的角色标识及可选用户标识；三个画像方法必须指定用户 | 第 2 节 |
| `write.memory_input` | 一份已成立的业务内容；不接受通话文本、通话总结或未提交草稿 | 第 3 节 |
| `search.query` | 文本检索条件或歌曲／事件精确过滤条件；范围过滤只能缩小可访问集合 | 第 4 节 |
| `search.max_candidates` | `none`、`context` 必须显式给出正整数，不超过配置 `max_candidates_limit`；限制排名融合后、关联扩展前的直接候选数。`complete_object` 必须为 `None`，不按相关性截取对象成员 | 第 4 节 |
| `search.association` | `none`：只返回命中内容；`context`：按对象类型补理解上下文；`complete_object`：请求显式指定对象的全部可访问内容，超限自动截断，本版仅开放漫步 | 第 7 节定义扩展规则 |
| `select.candidates` | 零个或多个召回结果，可含重复候选；只能属于当前 `access` | 第 5 节 |
| `select.context` | 本次回复的文本材料和已存在消息标识；不是 Agent 的可变 Context 对象 | 第 4 节 |
| `select.budget` | 最终材料数量及文本 token 容量上限 | 第 4 节 |
| `propose_user_profile.history` | 本次维护使用的摘要与有序对话文本 | 第 6 节 |
| `propose_user_profile.current_profile` | 当前用户的画像快照 | 第 6 节 |
| `commit_user_profile.proposal` | 已生成并冻结的完整画像替换提案 | 第 6 节 |

##### 2. 标识与访问参数

公开接口中的“对象”表示一轮对话、一首歌曲、一次漫步或一个动态线程等业务单元；“内容”表示其中可返回的记忆条目，例如一轮中的用户侧原文。调用方使用稳定引用定位它们，无需了解存储表、内部关系边或检索切片；内部组织见[数据模型与一致性](#数据模型与一致性)。

| 公开类型 | 字段或取值 | 含义及范围 |
| --- | --- | --- |
| `MemoryNodeRef` | `node_type: Literal["object", "content"]`；`node_id: str` | Memory 返回的稳定对象或内容引用，标识非空；不同于原始业务记录引用，不接受检索片段标识 |
| `MemoryObjectKind` | `Literal["chat_round", "proactive", "song", "citywalk", "dynamic_thread", "fact", "text_record"]` | 分别为对话轮次、主动发言、歌曲、漫步、动态线程、独立事实、迁移保留的独立历史文本；用于查询过滤和结果说明 |
| `MemoryContentKind` | `Literal["user_turn", "character_turn", "song_identity", "introduction", "lyrics", "summary", "observation", "post", "comment", "statement", "original_text"]` | 分别为用户侧原文、角色侧原文、歌曲名称及别名、简介、歌词、总结、见闻、动态正文、评论或回复、事实陈述、独立历史原文；用于结果说明 |

标识类型沿用代码库：`SkillInvocation`（`server/src/agent/skills/contracts.py`，携带技能调用的角色与用户标识）使用 `str` 和 `str | None`。用户标识使用既有用户 UUID 的字符串值；歌曲标识使用 `Song.uuid`（`server/src/infrastructure/persistence/song_knowledge.py`，歌曲知识表主键）的字符串值，不使用歌名代替。

本节所有 `*_id` 字段均为非空字符串，允许 `None` 的字段除外；不要求角色、轮次和事件标识符合 UUID 格式。候选结果中的 `revision` 为 Memory 生成的正整数修订号，用于后续复核；调用方原样传回，不计算或递增。画像不使用版本字段。时间使用带时区的 `datetime`，未知历史时间明确为 `None`，不得以导入时间冒充发生时间。

| `MemoryAccess` 字段 | 类型 | 含义及范围 |
| --- | --- | --- |
| `character_id` | `str` | 本次访问的角色标识，如 `luotianyi`；须对应已配置角色 |
| `user_id` | `Optional[str]` | 本次交互所属用户的标识；`None` 表示不属于特定用户的角色任务，不表示允许访问所有用户 |

`MemoryAccess` 不包含“授权上下文”、权限列表或聊天上下文。角色、用户以外还需要检查的动态可见性、评论归属及发布状态属于被访问记录的属性，见第 7 节。交互取消和回复批次的生命周期仍由技能及回复编排管理，不加入访问参数。

##### 3. 写入数据

`MemoryInput` 表达一份已成立的业务内容。`MemoryInputKind` 为 `Literal["chat_round", "proactive", "dynamic_post", "dynamic_comment", "song", "citywalk", "accepted_fact"]`。以下类型拟定义在 `server/src/agent/memory/contracts.py`。

| 字段 | 类型 | 含义及范围 |
| --- | --- | --- |
| `kind` | `MemoryInputKind` | 输入种类；动态中的用户评论和角色回复均为 `dynamic_comment` |
| `source_ref` | `Optional[MemorySourceRef]` | 整份业务输入的稳定引用；轮次、漫步报告等多材料输入必填。单材料输入及歌曲按下述规则派生时填 `None`，不重复填写 |
| `owner_character_id` | `str` | 产生或接纳记忆的角色标识；不等于所有可见性模式下的读取限制 |
| `subject_user_id` | `Optional[str]` | 两种用户私有范围必须填写所属用户标识；其余范围为 `None` |
| `visibility` | `MemoryVisibility` | 下表定义的四种可见范围 |
| `occurred_at` | `Optional[datetime]` | 业务发生时间；仅历史迁移允许未知 |
| `materials` | `tuple[MemoryMaterial, ...]` | 有序的原始材料，至少一项；第一版不允许文本材料和歌曲材料混合写入 |
| `event_id` | `Optional[str]` | 漫步活动标识；`citywalk` 必填，其余为 `None`。报告标识与活动标识不同，同一活动可以有多份报告；对象来源为 `citywalk_event/event_id`，输入来源仍为报告 |
| `dynamic_link` | `Optional[DynamicReplyInput]` | `dynamic_comment` 必填，其他类型为 `None`；描述原始评论的线程及直接回复目标，不是任意 Memory 边 |

`MemoryVisibility` 拟替换 `server/src/domain/memory_record.py` 中原枚举的取值；旧 `private` 的迁移规则见后文。

| 取值 | 含义 | 读取时的归属限制 |
| --- | --- | --- |
| `user_character_private` | 指定用户与指定角色的交互可见 | 用户和角色均匹配 |
| `user_private` | 指定用户与任意角色的交互可见 | 用户匹配，不按所属角色限制 |
| `character_private` | 指定角色可使用的记忆 | 角色匹配 |
| `public` | 公共知识或内容 | 不增加用户、角色归属限制；动态仍检查原始权限 |

写入材料采用联合类型：

```python
MemoryMaterial = TextMemoryMaterial | SongMemoryMaterial
```

| 类型 | 字段及类型 | 含义及范围 |
| --- | --- | --- |
| `MemorySourceRef` | `namespace: Literal["chat_message", "chat_round", "dynamic_post", "dynamic_comment", "song", "citywalk_event", "citywalk_report", "citywalk_material", "accepted_fact", "legacy_memory"]`；`record_id: str` | 原始记录类型与主键的组合，分别对应聊天消息、聊天轮次、动态正文、动态评论、歌曲、漫步活动、漫步报告、报告内稳定材料、已接纳事实和旧记忆 |
| `TextMemoryMaterial` | `source_ref: MemorySourceRef`；`speaker: Optional[Literal["user", "character"]]`；`speaker_id: Optional[str]`；`text: str`；`occurred_at: Optional[datetime]`；`citywalk_role: Optional[Literal["summary", "observation"]]` | 原始文本材料。正文非空白；对话原文填写实际说话者类别及非空 `speaker_id`，分别标明是用户还是角色、具体是谁；事实说明和资料正文的两字段均为 `None`；元组位置表示顺序 |
| `SongMemoryMaterial` | `song_id: str`；`name: str`；`aliases: tuple[str, ...]`；`introduction: str`；`lyrics: Optional[str]`；`uploader: Optional[str]`；`singers: tuple[str, ...]`；`lyric_keywords: tuple[str, ...]` | 一首歌的结构化资料。歌名与介绍非空白；别名、歌手和关键词元组可为空；歌词、上传者可缺失。保留现有 `SongKnowledgeCandidate`（`domain/agent/stimulus_values.py`，采集得到的歌曲资料）的字段语义 |
| `DynamicReplyInput` | `thread_post_ref: MemorySourceRef`；`reply_to_ref: MemorySourceRef` | 根正文引用的命名空间必须为 `dynamic_post`；回复目标只能为 `dynamic_post` 或 `dynamic_comment`。顶层评论回复根正文；回复评论时指向直接父评论，须经原始记录核验属于同一线程 |

**说话者与记忆归属。** `speaker` 表示发言者类别，`speaker_id` 表示该类别下实际发言者的标识；`owner_character_id` 表示记忆所属角色，`subject_user_id` 表示私有内容所属用户。归属不能代替作者，不要求发言者标识等于这两个归属字段之一。例如角色乙对角色甲说的话可归角色甲记忆所有，材料填写 `speaker="character"`、`speaker_id=角色乙标识`，而 `owner_character_id=角色甲标识`。

写入技能根据原始记录填写说话者类别及标识，Memory 核对其与来源记录一致，不通过归属字段推断或覆盖作者。动态的线程所属用户同样不能代替评论作者。说话者类别和标识必须同时填写或同时为空；类别与标识不匹配、与原始记录冲突或来源不可核验时明确失败，历史迁移按迁移预检规则处理。`MemoryExcerpt` 保留核验后的实际作者，使用方无需再次查询。访问范围仍由归属、可见性和原始权限决定，填写其他角色的作者标识不会改变归属或扩大权限。

第一版普通聊天仍按用户侧和当前角色侧分块；保留独立作者字段不表示本版增加多角色会话或多方分块机制。外部助手仅在外部历史展示和事实提取输入中标注，第一版不把其原话作为公共写入材料；资料不使用虚构的“叙述者”。

**引用的用途与派生规则。** 顶层 `source_ref` 由 Memory 写入与持久化实现使用，标识整份业务输入并防止重试重复写入；文本材料的引用由来源追溯、关联补全和 `select` 使用，标识各条原始记录。例如轮次 R1 的顶层引用是 `chat_round/R1`，材料引用是其中 U1、U2、A1、A2 的消息标识；R1 标识整轮业务记录，不是某个记忆条目的标识。

单条主动发言、动态正文及评论的顶层引用从唯一文本材料派生，调用方填 `None`；其他文本输入显式提供业务引用。歌曲的顶层引用从 `SongMemoryMaterial.song_id` 派生为 `song/<song_id>`，调用方也填 `None`。统一后的来源引用仍参与归属校验和幂等判断。删除输入中的 `group_id`：Memory 从轮次引用、歌曲标识、漫步 `event_id` 或动态根正文引用生成对象标识，不要求调用方重复填写。旧记忆的可靠历史分组关系由迁移适配器读取原始记录并恢复，不按邻接顺序猜测。

| `kind` | 材料与组合约束 |
| --- | --- |
| `chat_round` | 顶层引用为稳定轮次；仅在轮次正常完成或中断后写入；材料为本轮全部正式用户输入和已保存的角色回复；用户侧非空，角色侧允许为空；范围为 `user_character_private` |
| `proactive` | 只含角色正式发言；多材料时显式提供本次正式发言的业务引用；定向用户的发言默认 `user_character_private` |
| `dynamic_post` | 单项正式动态正文，`dynamic_link=None`；`global` 映射为 `public`，私有动态保持原用户及角色限制 |
| `dynamic_comment` | 单项正式评论或回复；`dynamic_link` 指定根正文及唯一直接回复目标；范围为 `user_character_private`，不能因根正文公开而公开评论 |
| `song` | 只接受一份 `SongMemoryMaterial`，范围为 `public`；不同时提交歌名、介绍或歌词的文本副本 |
| `citywalk` | 顶层引用为稳定报告，`event_id` 为活动标识；文本材料按发生顺序排列 |
| `accepted_fact` | 上游业务已接纳的事实或知识陈述，顶层引用为该陈述的稳定标识；可包含用户事实、角色事实或圈内术语。用户事实默认 `user_character_private`，显式共享可用 `user_private`；公共术语可用 `public`，角色私有经历可用 `character_private`。接纳不表示 Memory 验证了真假，须保留来源和适用语境 |

Memory 内部先将歌曲资料形成身份信息、简介和歌词内容节点，再在各节点内建立检索片段；结构化歌曲表继续作为资料正本。删除独立的 `MemoryInput.song` 字段，不再定义 `SongMemoryData`，调用方无需生成歌曲正文副本。

`MemoryInput` 不包含 `revision`。稳定来源用于防重复；轮次结束后的幂等写入及索引修订号由 Memory 内部维护，不要求调用方管理递增版本。第一版不因此增加通用记忆修改、事实冲突裁决或历史版本治理。用户画像直接替换，不引入版本校验。

`MemoryWriteResult` 字段：`object_ref: MemoryNodeRef` 为本次业务内容所属对象，`node_type` 必须为 `object`；`memory_ids: tuple[str, ...]` 为本次接纳的内容节点标识，至少一项，不包含对象或检索片段标识；`status: Literal["created", "unchanged"]` 分别表示新建和相同内容重试。返回结果不要求调用方保存写入版本。

一次 `write` 接纳一个业务单元，可返回多个内容条目标识；动态调用方仅填写 `DynamicReplyInput`，不传任意节点关系。内部对象和关系的建立规则见[内部关系与约束](#内部关系与约束)。

漫步材料需要区分总结与见闻：为 `TextMemoryMaterial` 增加 `citywalk_role: Optional[Literal["summary", "observation"]]` 字段；`citywalk` 输入的每项必填，其他输入为 `None`。同一活动只能接纳一份明确的活动总结；第二份不同总结须报冲突，不在第一版自动合并或覆盖。每份原始材料通过来源引用稳定定位，报告内有多项时由报告适配器提供稳定材料键，不能仅以列表下标作为身份。已有总结属于内容节点，缺失时不填占位内容。一个活动的多个报告复用同一对象；同来源材料重试幂等，不重复创建节点。

`MemorySourceRef.record_id` 由原始业务模块分配，`MemoryWriteResult.memory_ids` 由 Memory 分配，两者不相同。例如轮次 R1 包含 U1、U2、A1、A2 四条消息，一次写入产生 M1（用户侧）和 M2（角色侧）；R1 标识业务轮次，M1、M2 标识可检索的记忆条目。

##### 4. 查询与整理参数

`max_candidates` 是 `search` 的独立容量参数，不属于查询内容，不使用 `MemoryQuery.limit`。它限制排名融合后的直接候选，不限制关联材料数量；关联扩展另受返回节点与文本容量限制。基准实现 `E:/WorkSpace/chat-memory-benchmark/benchmark-2.2/harness/bench22/systems.py` 的 `QwenRag.retrieve` 为向量与 BM25 各取 40 项、融合保留 40 项、重排后保留 10 项。新版将融合候选池放在 `search`，重排和最终数量选择放在 `select`；40／10 是基准配置参照，不是所有场景的固定验收值。检索通道的池大小由 Memory 配置及 `max_candidates` 决定，不能小于本次请求的候选数；可用记录不足时按实际数量返回。

| `MemoryQuery` 字段 | 类型 | 含义及范围 |
| --- | --- | --- |
| `text` | `str` | 查询文本；仅在指定 `object_ref`、`song_id` 或 `event_id` 的精确读取时允许空字符串；`complete_object` 要求为空字符串，不作文本筛选 |
| `now` | `datetime` | 本次查询的当前时间，带时区 |
| `timezone` | `str` | 有效 IANA 时区名称，如 `Asia/Shanghai`；用于日期边界解释 |
| `scopes` | `tuple[Literal["public", "character", "user"], ...]` | 非空且不重复；分别请求公共、当前角色私有、当前用户可访问的两种用户私有记忆；`user` 包含当前角色的 `user_character_private` 及跨角色的 `user_private`；`user_id=None` 时不能请求 `user` |
| `kinds` | `tuple[MemoryObjectKind, ...]` | 按所属对象类型过滤，空元组表示不限制；不再使用写入输入类型，例如动态正文与评论都属于 `dynamic_thread` |
| `object_ref` | `Optional[MemoryNodeRef]` | 指定一个 Memory 对象，`node_type` 必须为 `object`；可来自写入或此前搜索结果。与 `song_id`、`event_id` 至多填写一项 |
| `date_from`、`date_to` | 各为 `date \| None` | 按指定时区解释的发生日期下界、上界，含两端；允许单边限制，下界不得晚于上界 |
| `song_id`、`event_id` | 各为 `str \| None` | 既有歌曲／活动业务标识的便捷过滤，由 Memory 解析所属对象；不是 Memory 节点标识。与 `object_ref` 至多指定一项；其他过滤条件取交集 |

| 类型 | 字段及类型 | 含义及范围 |
| --- | --- | --- |
| `MemorySelectionContext` | `reply_text: str`；`recent_materials: tuple[TextMemoryMaterial, ...]`；`present_source_refs: tuple[MemorySourceRef, ...]`；`user_profile: str` | 分别为当前完整回复任务文本、近期有序对话、已在回复上下文中的原始记录引用及画像描述。任务文本非空白；其余允许空值。没有画像时为 `""` |
| `MemoryBudget` | `max_items: int`；`max_tokens: int` | 最终材料单元数及其序列化文本 token 总量上限，均为正整数。token 指回复模型分词后的单位，使用回复链配置的分词器计数，包含材料标签及关联正文 |

##### 5. 召回与整理结果

| 类型 | 字段及类型 | 含义及范围 |
| --- | --- | --- |
| `MemoryObjectView` | `ref: MemoryNodeRef`；`kind: MemoryObjectKind`；`source_ref: MemorySourceRef`；`title: Optional[str]`；`occurred_at: Optional[datetime]`；`revision: int` | 所属对象的只读基本信息，`ref.node_type="object"`。标题可缺失，修订号为正整数；不把总结正文存入对象。不暴露无权限的对象信息 |
| `MemoryExcerpt` | `content_ref: MemoryNodeRef`；`source_ref: MemorySourceRef`；`source_field: Literal["text", "song_identity", "introduction", "lyrics"]`；`text: str`；`speaker: Optional[Literal["user", "character"]]`；`speaker_id: Optional[str]`；`occurred_at: Optional[datetime]`；`start: int`；`end: int` | 返回正文及来源，`content_ref.node_type="content"`。`source_field` 指明来源中的文本字段，普通文本为 `text`，歌曲为对应字段；歌名及别名按固定顺序序列化为 `song_identity`，渲染规则版本随索引保存。`start`、`end` 为该字段文本的字符半开区间，满足 `0 <= start < end`，正文对应此区间；合并对话节点内每条消息仍有自己的来源引用。非对话资料的作者两字段均为空，其他保留核验后的真实作者 |
| `MemoryCandidates` | `access: MemoryAccess`；`query: MemoryQuery`；`max_candidates: Optional[int]`；`association: Literal["none", "context", "complete_object"]`；`items: tuple[MemoryCandidate, ...]`；`complete: bool`；`truncated: bool`；`truncation_reasons: tuple[Literal["node_limit", "token_limit"], ...]` | 单次召回结果，无分页。`context` 的完整性指选定直接候选及其规则所需材料；`complete_object` 指整个可访问对象；`none` 指本次选定直接候选。`complete = not truncated`，未截断时原因元组为空；截断时至少有一个原因，即使结果为空也不能标为无命中。普通 Top-K 数量选择本身不算截断，也不声称已遍历全库 |
| `MemoryCandidate` | `content_ref: MemoryNodeRef`；`object: MemoryObjectView`；`content_kind: MemoryContentKind`；`revision: int`；`materials: tuple[MemoryExcerpt, ...]`；`related: tuple[RelatedMemory, ...]`；`evidence: tuple[RetrievalEvidence, ...]`；`truncated: bool` | 直接命中内容、所属对象、内容类型、内部修订号、命中正文、扩展内容及命中依据；`content_ref` 为内容节点，正文非空；`truncated` 表示该候选的直接正文或必要关联材料被容量截断。多个检索片段可命中同一节点，保留各自命中范围和依据，不由 `search` 做语义去重 |
| `RelatedMemory` | `content_ref: MemoryNodeRef`；`content_kind: MemoryContentKind`；`revision: int`；`materials: tuple[MemoryExcerpt, ...]`；`reason: Literal["turn_partner", "object_overview", "thread_root", "direct_parent", "direct_character_reply"]`；`truncated: bool` | 同对象内补充的内容，正文非空；原因分别为同轮另一侧、对象概览、动态正文、直接父项、角色直接回复。`truncated` 标注本节点正文是否被截短；不是独立语义命中，不伪造检索分数 |
| `RetrievalEvidence` | `channel: Literal["vector", "keyword", "exact"]`；`rank: int`；`score: Optional[float]` | 召回渠道、从 1 开始的名次和有限数值分数；精确读取可无分数，渠道分数不可直接比较 |
| `SelectedMemories` | `items: tuple[SelectedMemory, ...]`；`excluded: tuple[ExcludedMemory, ...]`；`token_count: int`；`source_truncated: bool` | 去重重排后的材料、未选原因及序列化后的实际 token 数；空结果允许，token 数为非负整数；任一输入召回结果被截断时 `source_truncated=True`，不能因整理而丢失该事实 |
| `SelectedMemory` | `object: MemoryObjectView`；`content_refs: tuple[MemoryNodeRef, ...]`；`materials: tuple[MemoryExcerpt, ...]`；`source_truncated: bool` | 一个对象范围内整理后的材料单元；内容引用和正文元组均非空，不跨对象错误合并；参与该单元的任一候选被截断时保留标记 |
| `ExcludedMemory` | `content_ref: MemoryNodeRef`；`reason: Literal["duplicate", "already_in_context", "irrelevant", "budget", "access_revoked"]` | 内容引用与未选原因，不附带已撤权正文 |

`MemoryMaterial` 是写入原始材料，`MemoryExcerpt` 是读取正文；两者不共用类型。公开结果不返回检索片段标识，局部命中通过内容引用和来源字符区间表达。`group_id` 被明确的对象引用替代，不能同时维护两种分组语义。

单次召回不提供续页机制。检索返回容量由配置 `max_returned_nodes`、`max_returned_tokens` 控制，均为正整数；前者限制实际返回的直接及关联内容项数，后者限制序列化后的总 token 数，包含对象标签、作者及截断标记。按回复模型配置的分词器计量。不同候选重复携带的正文按实际返回体积计数，不在 `search` 中执行语义去重。

`context`、`complete_object` 达到上述上限时自动截断，正常返回 `truncated=True`、`complete=False` 及具体原因，不抛容量异常。截断只影响返回材料，不修改持久化正文或分块方式。细则如下：

1. `context` 先按融合名次处理直接候选正文，再按同一候选顺序补关联。单个候选的关联优先级为：同轮另一侧；动态根正文、直接父项、角色直接回复；歌曲名称与简介；漫步总结。同类多项按发生时间、稳定来源顺序、内容标识排序。采用确定顺序，不调用重排模型。独立命中与已扩展正文重复时仍保留其候选依据，由 `select` 去重。
2. 节点数量不足时停止加入后续内容项；文本容量不足时保留当前材料能容纳的最长原文前缀，再停止后续材料。单个节点超限同样截短，更新 `MemoryExcerpt.start/end`，不生成替代总结。文本和作者保持对应；剩余容量连标签与非空正文也容纳不了时，省略该项。被省略的直接候选由结果级标记体现；关联缺失同时标记其所属候选。标记只描述容量，不泄露未授权内容的数量或正文。
3. `complete_object` 仅显式指定漫步对象，不经过相关性 Top-K。按发生时间升序，未知时间置后，再按稳定来源顺序、内容标识逐项读取，使用 `exact` 依据、`related=()`；超过节点或文本上限按同一规则截断。`complete_object` 表示请求范围，不承诺每次都能完整返回。无容量截断时才返回 `complete=True`。
4. 容量允许时保留完整轮次；关联扩展超限时允许出现部分轮次或部分正文，但必须标明截断，不能将其描述为完整对话。这是对原“容量不足即失败／完整轮次不可截断”设计的明确调整。`select` 与回复编排必须保留不完整信息。
5. 同一数据、配置、权限和查询应产生确定的截断边界。调用方若需其他部分，应缩小问题或按具体内容重新查询；重复同一请求不会自动位移，不承诺翻页读完。`none` 不作关联扩展，其异常容量情况仍明确失败；本节自动截断规则专用于 `context` 与 `complete_object`。

容量裁剪前先判断访问权限；无权内容不计入返回额度。请求期间使用一致的对象／内容快照，`select` 使用前再次复核权限和修订号。候选过期仍明确失败，与容量截断不同。

##### 6. 用户画像数据

| 类型 | 字段及类型 | 含义及范围 |
| --- | --- | --- |
| `UserProfileSnapshot` | `user_id: str`；`description: str` | 用户画像快照；未设置画像时描述为 `""`。画像仍按用户存储，不新增角色维度 |
| `ProfileHistory` | `summary: str`；`recent_conversation: tuple[str, ...]` | 更早对话摘要及按时间排列、已带说话者标签的近期对话文本；沿用现有画像更新器输入，两者均可为空 |
| `ProfileProposal` | `user_id: str`；`description: str` | 用于完整替换当前画像的目标描述，非空白；无变更由 propose 返回 `None`，不以空提案清空画像 |
| `ProfileCommitResult` | `status: Literal["updated", "unchanged"]`；`profile: UserProfileSnapshot` | 分别表示本次实际替换或持久化内容已相同；返回本次事务确认的画像，不携带版本和批次回执 |

##### 7. 接口行为、访问检查与失败语义

**访问检查。** `MemoryAccess` 只指定本次调用对应哪个角色和用户，不是任意读取许可。技能从既有 `SkillInvocation` 构造它，Memory 检查角色存在性及记录归属。公共知识允许按 `public` 范围读取；角色私有记录要求角色匹配；`user_character_private` 要求角色、用户均匹配，`user_private` 只要求用户匹配。`write` 的 `owner_character_id` 必须匹配 `access.character_id`；两种用户私有内容还要求 `subject_user_id=access.user_id` 且非空。普通聊天及旧数据默认保留用户与角色双重隔离；不得自动把它们提升为跨角色共享。`user_private` 必须由接入业务明确选择，读取权限不意味着其他角色获得修改原角色记录的权限。画像的用户标识必须与 `access.user_id` 一致，角色不参与画像存储键。

动态读取另按当前原始记录检查：正文必须存在且可见；私密角色动态还要求作者角色匹配；评论必须已发布且属于当前用户线程。依据为 `DynamicStore.read_thread`（`server/src/infrastructure/persistence/database/services/dynamic_store.py`，读取用户和角色可见的动态线程）的既有规则。Memory 通过注入的动态读取适配器复用这些规则，分别检查命中项和扩展项，不能仅依据索引中的可见性副本。此处检查的是对记忆正文的读取权限，不涉及对某种 Context 对象的访问。查询过滤和候选携带的 `access` 均不能扩大这一范围。

**写入。** `write` 校验原始记录类型、归属、正式提交状态及关系目标。新通话文本和通话总结即使改写 `kind` 也不接纳；既有通话事实仅允许按迁移规则处理。同一来源、相同内容重试幂等，同标识不同内容报冲突。聊天只接纳已正常完成或中断的轮次，并核对完整正式材料；按双方分别合并为至多两个条目。轮次未结束时不得写入，单条用户消息不先建立独立记忆。原始消息与轮次的对应关系由回复编排持久化，同一消息不得因重试移动到其他轮次。成功返回表示本次确认的内容可检索；索引失败传播异常，已成立的原始事实不回滚，具体提交顺序见“数据模型与一致性”。

**召回与扩展。** `search` 执行权限过滤、低成本召回和确定关系扩展，不做语义去重、模型重排或最终回复预算选择。底层同一索引标识的排名融合不属于内容去重。模式如下：

| `association` | 输入要求 | 返回范围 |
| --- | --- | --- |
| `none` | 普通文本或精确对象过滤 | 只返回直接命中的内容正文范围及对象基本信息，不加载其他内容节点。聊天单侧节点本身包含该侧所有消息；该模式不关联、不实施本节的自动截断 |
| `context` | 普通文本或精确对象过滤，默认值 | 在容量内返回直接命中与下表规定的必要上下文，超限自动截断并标记；扩展不受命中文本或日期过滤再次裁掉，但逐节点受权限限制 |
| `complete_object` | `max_candidates=None`，`query.object_ref` 必填且对象类型为 `citywalk`，`text=""`，`song_id`、`event_id`、日期边界均为空；`kinds` 为空或仅含 `citywalk` | 请求该对象的全部可访问内容节点；超出返回容量则自动截断并标记，不分页；不沿对象间边遍历。其他对象类型本版报 `ValueError`，不自动改为 `context` |

下表定义容量允许时的目标扩展范围；超过上限时统一按第 5 节截断，不以表中的“完整”“全部”否定截断契约。

| `context` 命中对象／内容 | 扩展规则 |
| --- | --- |
| 对话轮次任一侧 | 补同轮另一侧全部正式内容；单侧中断轮次只返回已有侧 |
| 主动发言 | 只返回本次正式发言 |
| 歌曲身份信息、简介或歌词 | 补完整歌名／别名及简介；不自动补完整歌词，歌词独立命中保留局部范围；上传者与歌手按已存简介资料呈现 |
| 漫步见闻 | 补活动标题、时间及已有总结；不补同活动所有其他见闻，不生成缺失总结 |
| 漫步总结 | 返回总结与活动基本信息；不自动展开全部见闻 |
| 动态正文 | 只返回正文，不加载评论 |
| 动态评论或回复 | 补根正文、直接回复目标，以及指向命中项的当前角色直接回复；与根正文重合的父项只定位一次。不补同级评论，不继续展开新增材料的回复 |
| 独立事实、迁移保留的独立文本 | 返回自身及来源，不推导人物关系或事实关联 |

深层回复不会把路径上的全部祖先带回，也不需要无界寻找“整棵树的根”。原始父项被删除或撤权时，先按原始权限规则处理命中项及可返回补充项，不暴露失效正文；只有无法解释的存储悬空才视为数据错误。所有模式均不沿 `contains` 或未来人物／作者关系跨对象扩展。扩展范围内缺少允许缺失的总结时不虚构内容；应有内容缺失或无法解释的关系悬空明确失败，不能冒充资料本来为空。

常规聊天使用 `context`，正常容量下补齐轮次；超限按明确的截断契约处理，不能静默当作完整轮次。漫步其他相关见闻由同一查询的独立召回产生候选；其相关性由后续 `select` 判断。精确歌曲／事件业务标识过滤会返回对象引用；请求完整漫步时可将该引用用于同一 `search` 接口的 `complete_object` 模式，无独立读取对象接口。

**整理。** `select` 不重新召回、不修改长期记忆；先复核命中和关联记录的权限及版本，再执行同轮／同资料合并、近期上下文去重、重排及预算选择。撤权内容剔除并给出原因；对象成员、关系或内容版本变化则整次调用报候选过期，由编排按当前输入重新 `search`，不混合新旧正文。完整对象查询的 `complete` 仅表示本次读取完整；若 search 已截断，或 select 因相关性、预算排除材料，回复编排须结合截断标记与 excluded 判断呈现范围，不能宣称完整展示。空候选返回空结果。同轮返回材料作为一个单元参加整理，即使该单元在 search 已被截断也保留标记；select 的预算不足时整体排除该单元，不再次截短，不通过重排或合并消除截断标记。回复取消或输入批次改变时，由编排丢弃不再适用的候选。

**画像。** `get_user_profile` 直接读取既有画像存储。`propose_user_profile` 只生成提案，无变更返回 `None`，不表示清空画像。`commit_user_profile` 将当前画像完整替换为所给提案；在单次数据库事务内读取当前持久化描述并比较，相同则不写入且返回 `unchanged`，不同则替换并返回 `updated`，不只依据可能过期的内存副本。比较使用画像生成阶段既有的规范化结果，不再调用模型改写提案。持久化适配器按用户串行完成比较和写入，避免两个相同提案并发时都按旧值重复写入；不需要公开版本号或提交操作标识。

提交不接受维护批次标识、不校验画像版本。并发提交以数据库实际写入顺序为准，最后一次成功写入生效；旧提案在其他提案之后再次提交时，也按替换语义执行。内容幂等只表示“当前内容相同则跳过”，不承诺识别历史上已执行过的操作或防止旧提案覆盖新画像。维护任务的调度与进度仍归维护模块管理。成功后以返回快照刷新调用方内存画像，后续读取以持久化值为准。

**失败。** 字段类型不符抛出 `TypeError`；非法枚举、空标识、无效字段组合或容量参数不合法抛出 `ValueError`；`context`、`complete_object` 的实际返回内容超限按上述规则截断，不视为参数错误；显式写入、画像操作及精确读取无权访问的对象抛出 `PermissionError`。普通召回中的不可见记录直接排除；精确目标不存在时也以 `PermissionError` 返回，保持现有动态读取的不区分语义。拟新增 `MemoryConflictError` 表示来源内容冲突，`MemoryCandidatesExpiredError` 表示候选版本过期，`MemoryIndexNotReadyError` 表示所需索引未就绪；均在 `agent/memory/contracts.py` 定义并向调用方传播。存储及模型异常按原异常传播，不新增自动回退；容量截断是已规定的正常返回行为，其他错误不得伪装成截断成功；保留下一节明确的画像生成兼容行为。

第一版不提供通用事实提取、可唱目录查询、直接向量写入或使用历史记录接口。`search` 不决定唱歌或表达方式，`select` 不引入独立注意力模型。

#### 用户画像兼容的具体实现

用户画像仍是一种记忆，第一版明确保留公开读取、生成提案和提交接口。它与原文片段不同：沿用现有画像存储和每轮直接注入方式，不额外复制进向量库，也不让 `select` 的预算把画像淘汰。

当前 `AgentMemory.propose_user_profile`（`skills/adapters/memory/facade.py`，委托画像更新器生成新描述）已有实际调用。`CognitiveMaintenanceSkill`（`skills/cognitive_maintenance/skill.py`，管理冻结维护批次）先生成提案并保存到批次，再经 `context.user.update_profile` 提交；通话维护在 `_call.py` 执行相同的提案／提交语义。新版保留此先后次序：

1. 维护技能读取当前上下文画像快照，调用 `Memory.propose_user_profile`；Memory 内部复用原 `UserProfileUpdater`（`skills/adapters/memory/profile_updater.py`，调用模型并规范化完整画像描述）。空结果表示保持原画像，不表示清空。
2. 维护技能将提案和输入范围放入现有冻结批次。批次已冻结时复用提案，不再生成；批次标识只用于维护流程，不进入画像提交接口。
3. 调用 `Memory.commit_user_profile(access, proposal)`，通过画像持久化适配器在原有用户描述位置比较并替换；同内容跳过，不记录画像提交批次或版本。维护进度失败后重试仍按当前内容比较，若期间已写入其他画像则执行本次给定提案的替换，不声称防止旧提案覆盖。画像仍按用户归属，不改成每角色一份。
4. 提交成功后以返回快照刷新 `context.user` 的内存画像，不能再次调用旧更新方法重复写库。随后仍由维护技能提交上下文压缩和维护进度；不宣称画像、压缩和进度原本就具有跨步骤原子性。
5. 上下文初始化的画像读取委托 `get_user_profile`，保留用户资料中其他字段的现有加载方式。导入导出沿用同一画像正本，不新增画像版本列或画像提交操作日志，也不重新生成正文；现有维护批次和冻结提案仍按既有恢复流程保存。

旧 `update_user_profile_by_context` 是一次生成并直接提交的便利接口，不作为新版第二条写路径保留；实际维护调用迁到上述提案／提交接口。旧 `propose_user_profile` 的兼容适配只转换参数到新接口，不持有另一份画像状态，调用方迁移后删除适配。画像更新器的生成失败／无更新语义在兼容期保持既有行为，数据库冲突和提交失败仍传播，不新增回退。

通话仍可通过这些接口更新画像，但不能写入通话片段或总结；“通话只召回”针对原文记忆条目，不取消已确认保留的画像维护。未来 dreaming 替换画像生成与维护算法时，由维护技能调用新能力，读取接口及画像正本迁移另行设计；第一版不提前实现 dreaming。

#### 与 skills 的配合

- `MemoryRetrievalSkill.search` 保留角色调用入口，改将 `SkillInvocation`（`skills/contracts.py` 中的受信技能调用身份）转换为 `MemoryAccess`，传入结构化查询。在输入预处理阶段显式传入 `max_candidates`，只返回候选及容量内的关联正文；截断标记随候选一起传递。回复准备阶段（topic planner，指回复规划职责）收集本批所有候选后调用 `Memory.select`，再组织回复。当前具体入口在 `ChatReplyHandler._generate_reply`，不能把旧 `TopicExtractionSkill` 等同于已实现的新规划器。通话工具需要直接可用结果时，由工具处理器显式依次调用 `search` 和 `select`；通话池保存稳定记忆身份，并在再次使用时参加权限复核。
- `MemoryWriteSkill` 负责从已成立的业务来源构造快照，统一调用 `write`。现有 `commit_fact` 可作为角色事实调用入口保留，但内部必须走 Memory；`remember_event` 的生成式事件提取从普通动态路径移除。没有独立“请记住”入口。
- `MemoryRetrievalSkill` 当前的 `get_song/list_songs` 混合资料和可唱状态。歌曲资料读取统一迁到 `Memory.search` 的歌曲身份／类型过滤，能力查询迁到 `SingingSkill`；`SongLearnedHandler`（`handlers/stimulus/song_learned.py`，记录学歌经历并生成动态）同步迁移，完成后删除旧混合入口。
- `ImportedMemorySkill`（`skills/imported_memory.py`，处理用户显式选择的外部历史事实提取）保留受控提取与冻结候选；结果以 `accepted_fact` 写入新 Memory。提取器移到该技能内部，不将通用事实提取混入 Memory（画像兼容模型除外）。外部助手在提取输入中明确标注为非当前角色，其原话不进入记忆；提取后的用户事实是非对话陈述，`speaker=None`、`speaker_id=None`，保留证据引用。通话总结从提取材料排除。
- 拟新增 `SingingDecisionSkill.decide` 接收当前输入、必要上下文、歌曲实体匹配结果、可唱候选及排除唱段，返回 `no_sing`、`sing(song_id, segment_id)` 或 `request_learning(song_id)`。结果必须引用已提供或已规范化的歌曲身份；无效输出直接失败。歌曲候选来源包含真实曲库，不能只依赖记忆是否召回歌曲。宽泛请求“唱首开心的歌”沿用现有曲库情绪候选能力，不把完整歌词曲库塞给回复模型。
- 现有 `SingingSkill.select` 若仍承担模型选段，将其配置明确为演唱决策内部依赖，不能再保留旧话题模型的一次重复演唱意图推断。第一版要求决策可独立配置，不强制所有选歌选段只有一次调用。

### 数据模型与一致性

#### 三层结构

本节约定：**记忆条目指内容节点**，不指业务对象，也不指向量索引切片。一次 `write` 接纳一个完整业务单元，可以创建一个对象及多个内容节点，也可以向已有对象接纳新内容；第一版不接受把互不相关的业务单元混合批量写入。

| 层次 | 职责与标识 | 第一版示例 |
| --- | --- | --- |
| 业务对象 `MemoryObject` | 表示稳定的事物、事件或互动单元；具有 Memory 对象标识，不要求有正文 | 对话轮次、主动发言、歌曲、漫步、动态线程、独立事实；迁移时可保留独立历史文本对象 |
| 内容节点 `MemoryContent` | 对象内有独立含义的内容，即记忆条目；具有内容节点标识，每项恰属一个对象 | 用户侧原文、角色侧原文、歌词、简介、总结、见闻、动态正文、评论 |
| 检索片段 | 为向量或关键词检索生成的切片，只持有内部片段标识、内容节点引用和原文位置 | 歌词窗口；片段不是新业务节点，不能成为关系端点 |

对象和内容构成归属结构；动态的回复边另形成内容之间的树。总结是对象的一项内容，不是对象本身：漫步没有总结仍保留对象；补齐总结不改变对象标识。歌曲作者、歌手暂时是资料字段，不提前建立人物对象。日程与活动未来可通过对象间关系组织；第一版按日期过滤活动，不创建日程对象或自动生成每日总结。画像继续走既有兼容接口，不在本版迁入人物对象。

| 对象类型 `MemoryObjectKind` | 内容类型 `MemoryContentKind` 与约束 |
| --- | --- |
| `chat_round` | 一个 `user_turn` 和至多一个 `character_turn`；保留各自有序原始消息，不逐句创建内容节点 |
| `proactive` | 一个 `character_turn`，不附加此前用户消息 |
| `song` | `song_identity`（歌名及别名）、`introduction`，有歌词时增加 `lyrics`；上传者、演唱者保留在歌曲结构化资料及简介呈现中 |
| `citywalk` | 零或一个已有 `summary`、零或多个 `observation`，至少存在一项内容；不要求生成缺失总结 |
| `dynamic_thread` | 唯一 `post` 与零或多个 `comment`；评论和角色回复均为 `comment`，保留实际作者 |
| `fact` | 一个 `statement`，可为私有事实或公共知识陈述 |
| `text_record` | 一个 `original_text`；仅供缺少轮次证据的既有文本迁移，既不是事实提取结果，也不伪造为新对话轮次 |

`MemoryObjectKind` 和 `MemoryContentKind` 的公开取值见接口规范；本表约束内部对象与内容的组合及数量。内容类型由结构化输入和原始记录确定，不由模型猜测。每个对象只允许表中对应的内容类型。

#### 内部关系与约束

`MemoryRelation` 是内部关系类型，拟定义在 `server/src/agent/memory/model.py`，不属于公开写入参数。端点复用[公开引用类型](#2-标识与访问参数) `MemoryNodeRef`，不使用原始业务引用 `MemorySourceRef` 或检索片段标识。

| 类型 | 字段及类型 | 约束 |
| --- | --- | --- |
| `MemoryRelation` | `from_ref: MemoryNodeRef`；`relation_type: Literal["part_of", "reply_to", "contains"]`；`to_ref: MemoryNodeRef` | 完整有向边，起点、关系类型、终点均必填；由 Memory 构建和保存，不作为任意关系写入接口 |

| `relation_type` | 方向 | 字段与结构约束 | 第一版启用范围 |
| --- | --- | --- | --- |
| `part_of` | 内容 → 对象 | 内容恰有一个归属对象，禁止孤立、多重归属；对象类型与内容类型匹配 | 所有内容节点 |
| `reply_to` | 内容 → 内容 | 起点为评论，终点为正文或评论；同属一个动态线程；每条评论恰有一个直接回复目标，正文没有此边；禁止自环及循环 | 动态；顶层评论指向正文 |
| `contains` | 对象 → 对象 | 禁止自环和循环；同一对象可参与多个明确的组合关系，不因此复制对象 | 预留语义，第一版没有写入来源，不创建、不遍历；输入或迁移遇到此边时列为不支持，不能静默接纳 |

相同三元组只保存一次；端点必须存在或在同一事务内创建，类型或归属冲突立即失败。原始回复目标存在但未接入 Memory 时，先按既有接纳范围与权限接入目标，不能创建虚假占位正文，也不能借此接纳无权访问的内容。新增独立内容不能改变已有对象其他内容的归属。动态线程以根正文权限确定对象基本信息的可见范围，评论各自保留用户与角色范围；看到对象不代表有权读取全部成员。节点和已知关系在同一存储事务内提交；查询时仍逐节点核验当前权限，边不授予读取权利。

第一版不采用通用关系发现、无界祖先查找或图推理。组成关系和回复关系的约束分别检查，不把整个系统强制为单棵树。未来作者、人物关系可以增加有类型的对象间边，但不自动参与现有检索扩展。

写入方不传 `MemoryRelation`。轮次、歌曲和漫步由 Memory 根据业务结构建立对象及 `part_of`；动态评论的边起点由当前评论材料确定，目标由 `DynamicReplyInput` 的原始引用解析为节点引用，然后保存完整的 `reply_to` 边。不存在从顶层输入引用隐式推断所有关系起点的通用规则。

对象归属通过 `part_of` 定位，根正文通过所属线程的唯一 `post` 定位；动态直接父项沿 `reply_to`，角色直接回复按反向边查找。这些定位操作只实现接口规定的扩展范围，不因存在额外关系而扩大返回内容。

#### 持久化与一致性保证

复用 `infrastructure/persistence/database/sql_database.py` 的 `AgentMemoryRecord`（`agent_memory_records`，内容节点正本）及 `MemoryChunkRecord`（`memory_chunks`，检索投影）。新增业务对象与完整关系结构，不将可唱状态写入记忆正本。

| 数据 | 拟定持久字段／约束 |
| --- | --- |
| 来源表 `memory_sources` | `source_id`、类型、角色／用户、权威来源引用、Memory 内部修订号、内容摘要、索引版本、状态；来源身份在相应作用域唯一 |
| 对象表 `memory_objects` | 对象标识、`MemoryObjectKind`、业务来源引用、标题、发生时间、归属及内部修订号；对象不存总结正文，成员变化推进修订号 |
| 内容节点与原始材料映射 | 复用 `agent_memory_records` 保存内容节点，补内容类型和内部修订号；有序材料映射保留来源、说话者、正文区间及顺序。同一普通聊天消息仅属于一个轮次；对象归属以唯一 `part_of` 为准 |
| 关系表 `memory_relations` | 起点类型／标识、关系类型、终点类型／标识；三元组唯一，执行前述端点类型、唯一归属和无环约束。第一版只生成 `part_of`、`reply_to` |
| 片段与索引 | 确定片段身份、所属来源版本、正文、词项、向量、模型与分词配置摘要；同轮两侧是不同内容节点，片段引用节点并记录原文区间 |
| 迁移批次 | 源快照摘要、规则版本、输入／输出数量、逐来源映射、失败与未决记录、切换状态 |

原始聊天、动态及活动报告仍归其原模块所有；歌曲知识正本及其更新入口归 Memory 管理，外部采集模块保留采集证据与解析职责。Memory 不成为修改动态、发送消息或修改可唱曲库的入口。动态等独立内容的正式记录与待索引来源登记在同一 SQL 事务中提交；聊天则将轮次结束状态与待写入登记原子提交，逐句正式记录只保存原文和轮次关系，避免进程退出导致漏写或提前索引单句。索引不是事实正本。

一次 `write` 先校验输入来源和权限，持久化内容并由内部生成修订号，再构建向量及关键词投影，最后标记索引版本就绪。跨 SQL 和向量存储不承诺原子事务。失败记录来源及版本并向上抛出，不删除已成立业务事实；不自动忽略向量失败、切成纯关键词或重走旧路径。后续显式重试写入或运维修复从持久来源重建，幂等收敛。

查询固定来源版本快照，拒绝使用不匹配的旧投影；涉及当前授权范围的未完成索引时明确报告索引未就绪，不假装查询完整。启动检查索引代际、模型维度和分词版本；不一致需显式重建。整库未就绪不能启用新记忆业务。取消发生在正本提交前可中止，提交后保留事实与未就绪状态；不把取消标为成功。

### 预处理与回复准备的衔接

输入预处理完成文本理解后，调用记忆检索技能执行 `search`，将候选连同输入身份、查询和版本放入该次处理结果。连续多条输入在一次回复批次中汇合；回复准备阶段收集全部有效候选，并以最终话题、近期对话和画像调用 `select`。必要时可以对合并后的话题再做一次召回，但这不是每条输入的必经额外模型调用。演唱决策在同一准备阶段独立执行，正式回复只接收整理后的记忆、画像及演唱计划。主动发言和通话没有同样的文字预处理时，由各自编排依次调用召回和整理，不能把两步重新隐藏进 `search`。

### 各来源接入时点

**普通聊天。** `ChatReplyHandler`（`handlers/stimulus/chat.py`，按到期批次生成回复）与回复编排负责确定轮次，`ReplyDelivery`（`processing/reply_dispatch.py`，保存正式回复并交付行动）负责登记正式消息。调用时点如下：

| 时点 | 原始记录与轮次处理 | Memory 调用 |
| --- | --- | --- |
| 每条用户消息到达 | 保存聊天原文并加入待处理输入 | 不调用 `write`，不建立单句记忆 |
| 固定本次回复的输入批次 | 分配稳定轮次标识，持久化全部用户消息与轮次的关系 | 仍不写记忆 |
| 每句角色回复正式成立 | 保存原文及轮次关系；草稿不纳入 | 不逐句调用 `write` |
| 轮次正常完成或中断 | 冻结本轮正式材料，将结束状态与待写入登记原子提交 | 经记忆写入技能调用一次 `write(chat_round)`，用户侧全部输入合成一个条目，角色侧全部正式回复合成另一个条目；没有正式回复时只生成用户侧 |
| 写入失败或进程恢复 | 读取持久化轮次状态和待写入登记，从相同原始记录重建完整材料 | 使用相同轮次标识重试，不追加重复条目，不重新生成角色回复 |

未形成轮次的用户输入仍保留为待处理消息，不提前成为记忆。已固定批次但尚未正式回复的取消场景，将该轮标记为中断并写入用户侧；进程退出时，恢复流程先根据持久状态将未结束轮次收尾，再登记写入。记忆失败记录并向上传播；待写入登记用于显式重试和恢复，不构成静默回退。

正常路径每轮只写一次；重试可以重复调用，但同一轮次只形成一组稳定条目。主动发言在本次发言完成或中断后以 `proactive` 写入，仅包含已正式保存的角色发言。当前“正式”仍以聊天记录成立为准，不改为客户端播放完成。当前未结束轮次的原文通过近期上下文参与回复，不依赖提前索引。索引模型调用不插入逐句语音交付路径，后续查询对所需未就绪索引明确失败。

**通话。** `LookupCallMemoryHandler`（`handlers/action/call_memory.py`，实时通话的记忆工具行动）及其他已启用的通话检索入口共用新读取接口，不改变现有检索触发方式，不强制新增每轮查询。保留上下文中的已召回记忆池，但使用前复核授权。`skills/cognitive_maintenance/_call.py` 移除事实提取与写入分支，继续画像、概要、压缩与进度提交；聊天回填、迁移、显式外部提取均识别并排除通话总结。已有通话事实仅以旧记忆迁移进入。

**动态。** `DynamicObservedHandler`（`handlers/stimulus/dynamic_observed.py`，接纳用户动态／评论并决定回复）不再先提取事实，按实际接纳的正文和评论同步来源。`PublishDynamicHandler` 与 `ReplyDynamicHandler`（分别位于 `handlers/action/dynamic.py`、`dynamic_reply.py`，提交发布效果）在正式发布成功后以返回的持久身份接入；数据库发布事务同步登记来源，索引失败不能将已经发布的事实报告为未发布，更不能重新发一份动态。正文命中只返回正文，评论命中补正文、直接父项及该项的天依直接回复；不递归、不补同级其他评论。共享正文在结果合并时只呈现一次。删除／撤权后权威读取拒绝已失效资料，索引清理不得决定可见性。

**歌曲。** 外部采集与解析仍在世界任务中完成；接纳流程校验来源和业务规则后，只调用一次 `Memory.write(access, memory_input)`，其中输入类型为 `song`，`materials` 仅包含一份 `SongMemoryMaterial`，携带稳定歌曲标识、歌名、别名、歌词、简介及已有署名。来源引用由歌曲标识派生，不传入版本号或重复正文。禁止事实接纳处理器或技能先写歌曲数据库、再调用 Memory 建索引；它们经统一记忆写入技能提交资料，不新增独立歌曲存取门面。接纳后需要触发的角色行动仍由技能／处理器编排。

Memory 内部封装现有结构化歌曲存储，不要求将歌曲表压成通用文本表。歌曲表是歌曲资料的权威正本，通用记忆记录保存其来源引用和检索投影，不再维护另一份可独立修改的歌曲资料。歌曲正文与待索引登记在歌曲存储自身的事务中提交；若歌曲库与通用记忆库是不同数据库，登记保存在歌曲库，不能声称跨库 SQL 原子提交。歌曲写入在同一歌曲标识下串行处理；首次持久化内容后内部生成修订号，后续投影按歌曲标识和内部修订号幂等构建。第一版同标识同内容用于重试，同标识不同内容明确报冲突，不提供无版本校验的任意资料覆盖；采集资料修订协议留待后续设计。只有全部就绪才返回写入成功；失败明确暴露，保留已提交资料与未就绪状态，显式重试同次写入可继续构建，不重复新增歌曲、不静默使用旧索引冒充写入成功。

歌名／别名和歌词按已有段落或固定长度窗口索引，保持字符偏移和原文；不是对普通聊天逐句拆分。简介与已有署名可通过歌曲关联返回。调用方查询歌曲资料统一使用 `Memory.search`：提供规范歌曲身份时直接定位该歌曲的授权资料，不要求先语义召回；已知歌曲不存在或不可访问时按精确读取的错误契约失败，不猜测替代歌曲。既有歌曲知识候选查询使用同一接口的歌曲类型过滤与 `max_candidates`，不把有界召回声明为完整曲库枚举；`SingingSkill.catalog` 只枚举可唱目录，不代替知识目录。`search` 返回资料候选，回复准备阶段通过 `select` 合并并重排，不恢复独立的歌曲知识公共门面。

实际演唱仍查询 `SingingSkill` 的可唱状态、唱段和音频，资料中的歌手、歌词或歌曲存在性都不能证明可唱。歌曲知识 ID 与现有演唱目录身份不同的，迁移时保留显式映射，不通过同名字符串强行合并作品版本；无法确定的映射列入预检，不阻止该资料作为“尚无已确认演唱资源”的知识存在。公共歌曲资料不得携带用户私有信息。


**漫步。** 当前 `world/citywalk/runtime_scheduler.py` 调用 `memory_ingestor.py` 的 `CitywalkMemoryIngestor` 直接写向量，必须停止这条旁路。任务继续保存正式活动报告，经 WorldObservation（世界观察事实）接纳后，由 `CitywalkObservationHandler`（`handlers/stimulus/citywalk.py`，接纳完成活动并生成动态）同步活动及原始见闻，再决定表达。使用报告／活动稳定身份，不以日期充当场次身份。既有 TRAVEL 事件可能只保存摘要，迁移不能虚构明细。

### 检索、关联与容量

1. 在任何模型调用前确定可见来源；向量和 BM25 两路都先限制授权范围，不先取全库前若干条再过滤。动态补全逐项重新授权。
2. 预处理调用 `search`，查询使用当前输入及有界近期文本，不调用生成模型生成记忆关键词。中文分词使用基准的同版方案并记录配置。两路按排名融合（RRF，即倒数排名融合），不直接相加不同尺度的原始分数。
3. `search` 将种子命中补全为聊天轮次或动态直接关联候选，保留歌词和漫步的局部命中依据，并按 context 规则补概览，不去重重排。回复准备阶段将同批所有候选交给 `select`，按对象、内容引用及原始身份合并重复，再对实际准备送入回复的材料重排、分配预算，并保留已有截断标记。不能在各预处理输入上分别重排截断后再假装完成全局选择。
4. “昨天漫步”等明确日期查询由受控日期解析转成查询过滤，采用传入时区和当前时间，不再生成 `/YesterdayCityWalk` 魔法关键词。第一版支持今天、昨天、前天及明确日期；复杂模糊时间可按普通检索处理，不声称精确日期过滤。完整经历使用 `search(association="complete_object", max_candidates=None)`，显式传入漫步对象引用，一次读取、超限截断并标记，不提供游标或续页，不触发通用多跳。
5. 召回和整理分别设容量：普通 `search` 由 `max_candidates` 限制融合后的直接候选；扩展和完整对象读取由 `max_returned_nodes`、`max_returned_tokens` 限制实际返回量，超限按接口规则自动截断，不调用重排模型。配置还须给出两路内部候选池与重排输入上限。`select.budget` 限制最终材料数和 token 数，预算不足时排除材料单元；不得将容量裁剪后的空结果伪装成没有相关记忆，不得将部分事件或对话宣称完整。
6. 写入时超过 embedding 模型单次输入上限，或整理时超过重排模型输入上限，仍明确失败，不暗中修改持久化分块；search 的返回容量截断按其独立契约执行。记录来源并拒绝该次索引／选择。上线前用现有消息长度上限核对模型容量，或在 SPEC 复审时另行确认长消息窗口方案。此项是明确的首版容量限制，不承诺任意长度文本。
7. 检索配置、身份和模型失败直接暴露。现有通话规范若规定检索失败可沿用记忆池，仅保留该既有场景，并复核权限；不扩展为普通聊天的通用降级。

### 数据迁移方案

#### 迁移范围与映射

迁移是数据进入新系统的过程，不是记忆内容类型，不定义迁移专用的 `MemoryInput.kind`。已有可靠来源和类型时映射到对应内容类型；只有事实正文时按 `accepted_fact` 保留，不伪造聊天原话。来源缺失时保留 `legacy_memory` 引用并在迁移记录中标明缺失；迁移批次、旧标识、转换规则独立保存。`legacy_memory` 仅表示可追溯的旧记录位置，不覆盖已有来源。无法安全映射的记录列入预检阻断项，不能凭迁移标签绕过新通话内容禁止入库的规则。

| 现有数据 | 新版处理 |
| --- | --- |
| `agent_memory_records` 与 `memory_chunks` | 保留原正本身份、归属、正文、时间和来源；写新投影，不因有原始聊天而删除提取事实 |
| 仅有旧向量正文或旧 `memory_records`／更新记录 | 按稳定原身份归档来源；只迁移最终有效内容，不把删除命令复活为事实；要求可核对用户与角色归属 |
| `legacy_character_memory_ids` 配置中的旧角色记录 | 仅迁移清单中已核实的角色经历；显式改归属，不把同名用户全部当角色 |
| 旧聊天原文 | 有确切轮次映射则恢复两侧；缺少映射时保留原文、原类型及“不具备轮次关系”标记，不按交替消息或日期猜配对；由离线迁移适配器保留已有历史片段，不经正常聊天写入接口伪造单消息轮次。无轮次原文统一映射为 `text_record`，不能安全保留来源或作者的记录列入预检，确认映射后再切换 |
| 旧通话数据 | 保留已存在的有效记忆正本；不从历史通话总结或维护批次新提取／构建记忆 |
| 歌曲知识及曲库 | 保留现有结构化歌曲表、歌曲 ID、别名、歌词、简介及已有署名和来源，存取职责迁入 Memory，按同一歌曲身份重建检索；消除技能侧的独立写库入口。曲库与音频仍由演唱模块持有，迁移知识不修改能力 |
| 漫步资料 | 有活动身份则建漫步对象，报告明细建内容节点；只有摘要则保留摘要并标注明细不可恢复。同日记录不自动合并 |
| 动态与评论 | 只迁移角色已接纳或正式发布、且有权访问的范围；按根正文建立线程对象，并按真实父子关系建立 `reply_to`，不能扫描全库后宣称全部被角色知晓 |
| 画像、上下文、进度 | 保留画像正文、归属及原存储位置，不新增画像版本或画像提交回执，保留既有维护批次与冻结提案；初始化上下文从 Memory 兼容接口读取；新索引版本独立维护，不能复用认知维护进度跳过数据 |

迁移按三层分别核对：

1. 以可靠轮次、歌曲、活动及动态根正文建立对象；同一归属范围内的同一业务标识只映射到一个对象，公共歌曲按歌曲标识统一定位。旧组标识仅作迁移映射键，不继续作为第二套公开标识。
2. 旧有效记忆正本尽可能沿用为内容节点标识；合并或拆分时记录逐条映射。歌曲建身份信息、简介、歌词节点；漫步总结与见闻分开，空总结不创建空节点；动态正文和评论分别建节点。
3. 有确切轮次证据的聊天形成双方节点；无轮次证据的原文放入独立 `text_record` 对象，保留 `original_text` 和实际说话者，不标成事实、完整轮次或角色承诺。无法核实作者时列入预检，不伪造作者。
4. 从原始记录生成 `part_of`、`reply_to`，核对唯一归属、线程一致性、目标存在性及无环约束。已有完整父链不能自动变为检索时返回全部祖先的规则。发现未知关系、`contains` 或不能安全映射的边，列为阻断项并保留报告，不静默丢弃或扩展范围。
5. 检索片段从内容节点重建，旧向量标识只用于核对迁移来源，不能成为关系端点。改变歌词切片参数不得改变歌曲对象、歌词内容节点或关系标识。
6. 验收分别记录对象数、内容节点数、片段数及边数，不要求它们相等；所有有效旧记录必须可追溯到目标节点或明确处置结果。验证没有总结的漫步仍可精确定位，且完整对象请求只覆盖该对象，超限返回可核对的原文截断范围与标记。

部署数据未在本轮读取，数量、归属完整度和历史轮次可恢复比例必须由预检报告给出，不以源码字段存在推断线上数据齐全。

#### 切换流程

1. **只读预检**：列出版本、数据库与索引位置、来源数量、孤立向量、旧配置、未知归属、缺失资料和未完成维护批次，生成确定的迁移计划。未知归属和非法关系是切换阻断项，不自动猜测或丢弃；人工修正来源清单后重跑。
2. **停止写入并备份**：停业务运行时，等待聊天和通话收尾及已提交事务完成，保留管理入口。若仍有旧维护未完成，不启用新代码处理旧冻结候选；先在旧版本显式收尾，无法完成则阻止切换。备份 SQL、旧索引、歌曲／漫步必要资料、配置和版本清单，并校验摘要。
3. **离线构建**：在新索引代际构建规范来源、关系、向量和词项索引；旧存储不覆盖。按固定来源身份与版本记录进度，重跑复用成功结果，失败明确退出。数据结构升级增加表／列，第一版不物理删除旧表。
4. **核对**：逐来源比对身份、正文摘要、归属及处理结果；每条有效旧记录必须有新记录或经确认的处置说明。运行 A15、A18—A21、A26—A31 和已知歌曲／漫步查询，检查用户／角色隔离及通话总结排除。
5. **切换**：迁移报告无阻断项后，在停写状态提交新 schema 与索引代际标记，启动仅支持新配置的代码；未完成迁移则启动失败。删除旧运行时读取兼容和直接向量写入路径，不通过双读长期维持旧系统。
6. **回退与清理**：不提供自动回退。只有尚未恢复写入时，运维可显式恢复整套备份和旧版本；恢复写入后不能简单还原旧库丢弃新数据，需另行制定数据补偿计划。备份按维护者保留策略处理，不由本功能自动删除。

#### 导入导出与配置

可见性迁移将旧 `private` 一律转换为 `user_character_private`，不默认跨角色共享；其他范围保持原意。显式新建的 `user_private` 导入导出必须保留该范围和所属用户，不能重新附加所属角色过滤，也不能扩展到其他用户。迁移适配器与查询过滤同时更新，不能只改枚举文字。

当前 `infrastructure/data_transfer/_schema.py` 的 `VERSION=1`。新增归档版本 2，携带业务对象、内容节点、有序原始材料、来源映射及完整关系三元组，不导出可重建向量或检索片段身份。新版读取器明确支持版本 1 到规范来源的单向转换；这是文件格式兼容，不是旧运行时记忆检索兼容。版本 2 遇不支持的旧服务端明确报错，不降级丢关系。跨用户恢复沿用现有身份重映射，按对象和内容的独立映射重写关系两端及来源身份，不复制旧权限；不得仅替换边终点或把片段标识恢复为节点标识。

保留 `application/user/data_transfer/service.py` 的预览、停用相关交互、备份、事务回执语义，以及 `transfer_projections.py` 的显式投影补偿职责；新索引重建纳入同一流程，不能 SQL 成功却把缺索引的恢复报告为完成。仅展示的外部历史继续排除，显式提取入口见 A21。

配置新增 Memory 模型／索引版本、两路候选池参数、`max_candidates_limit`、`max_returned_nodes`、`max_returned_tokens` 及独立演唱决策模型。移除草案中的每页容量配置和游标状态设计；调用方迁到 `max_candidates` 与截断标记。画像模型配置保持，画像迁移不补版本或操作标识；内部索引修订号仍独立保留。普通 `topic_extractor`、显式记忆短语和普通提取模型配置在迁移工具中给出旧键处置，运行时遇未迁移旧键报错；显式外部导入提取模型迁到其专用配置，不被误删。未配置模型或索引未就绪不静默禁用检索。若保留既有显式“关闭长期检索”配置，查询明确返回 disabled 状态、正式来源仍保存，重新开启需完成索引构建，不返回含糊的空命中。

## 备注

### 关键技术选型

- 保留独立 Memory 模块，统一写入与读取；采用 SQL 规范正本、可重建索引和少量确定关系。第一版不引入独立记忆进程或图数据库。
- QwenRAG 是检索算法参考，不整体复制基准内存存储、评测网关和按考试截止点回滚的实现。基准代码的位置与作用见 PRD 第 3.1 节。
- 图片／音频消息使用现有预处理确认的文本描述及原消息身份，不把二进制文件直接当文本索引；普通语音消息不等于实时通话。
- 角色画像更新仍需要模型，由 Memory 公开兼容接口封装；认知维护决定触发、冻结与提交进度，不自行持有另一套画像算法。已记录的事实与可重建投影分开，错误在产生位置记录后传播。

### 非目标

不实现新通话全文持久化或通话总结索引；不实现 dreaming、通用冲突裁决、主动提及账本及降权、专门表达策略引擎、日期到期候选、自动人物／项目聚合、通用多跳、全领域知识采集或专用注意力模型训练。不变更客户端界面和协议中的聊天呈现，不把正式记录等同于播放完成。

### 未来目标

后续持久化完整通话文本，按用户与天依双方分别分块、轮次关联；再依据评测失败案例引入时间候选、表达策略、定时整理和自动关联。新增能力应在 Memory 内部扩展实现，除非调用方确实需要新的业务语义，不让 skills 学习索引细节。

### 开发拆分与审查事项

建议依次交付：规范来源与迁移预检；Memory 混合检索及普通聊天接入；歌曲／漫步／动态关联及演唱拆分；通话只读与维护调整；归档迁移、集成验收和旧路径删除。每个交付明确对应 A 编号，不能仅因接口存在视为完成。

正式实施前需由非作者开发者审核模块接口、正式记录与索引登记事务、历史不确定来源的处理和 A22 门槛。本轮只完成草案，无独立审查结论。`docs/代码地图.md` 与 `CONTEXT.md` 目前描述旧认知维护职责，属于实现后需同步的文档；本轮不擅自修改，下轮随实施范围安排更新。
