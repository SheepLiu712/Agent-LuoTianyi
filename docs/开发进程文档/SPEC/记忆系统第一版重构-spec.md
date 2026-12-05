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
| A04 | 用户输入已正式保存，生成被取消；另一场景中天依前两句已写正式记录，第三句仅为草稿 | 用户输入保留；前两句组成该轮天依侧内容节点，第三句不入库；每条消息到达和回复分句期间不调用 `write`，轮次结束或中断后统一写入；无正式回复只生成用户侧；调用方判断结束或中断并冻结完整正式材料，保证作者和消息归属准确；失败恢复使用相同轮次及冻结材料重试。Memory 只校验输入结构、归属和权限并保证存储幂等，不回查聊天记录或判断正式状态；调用方不提供版本号。该保证表示正式记录成立，不宣称客户端已收到或播放 |
| A05 | 对空库查询；对含同义描述和罕见歌名的固定语料查询 | 空库返回空结果；语义与关键词两路均可贡献候选，融合及重排可追溯；检索不先调用生成模型改写关键词 |
| A06 | 近期上下文已包含命中的完整轮次 | 不重复注入；若只含一侧，补齐另一侧且不重复已有消息 |
| A07 | 歌曲甲具有歌名、别名、歌词、简介；输入唯一歌词片段；另输入与歌名重合的普通用语 | 容量允许时前者返回所属歌词节点整段正文及 context 资料；后者不因词面命中强制演唱或加载未命中的歌词。多个歌词窗口命中经 select 后只使用一份内容，调用方不读取分片或字符区间 |
| A08 | 同日两次漫步分别经过花店、书店；询问“昨天花店买了什么” | 日期按指定时区计算，命中正确活动细节，不把同日活动合并；问完整经历时按该活动顺序返回材料 |
| A09 | context 关联材料或 complete_object 漫步内容超过返回节点／token 上限；包括单节点超限与极小剩余额度 | 正常返回，不抛容量异常；按确定顺序截断原文，标记 truncated=true 及原因，不返回字符区间；空返回也保留截断原因，select 不自动补回被截断正文，回复不宣称完整、不提供续页 |
| A10 | 输入“聊聊歌曲甲”及“请唱歌曲甲副歌”；曲库只有一个可用副歌 | 前者允许不唱且不由知识命中自动触发；后者输出并执行对应歌曲与唱段。实际演唱计划与回复指令一致 |
| A11 | 明确请求歌曲乙但没有可用音频；或 Reply 输出不存在的歌曲／唱段 | 未学会的明确请求走既有学歌行为，不伪称可唱；无效结构或伪造资源身份报错，不静默换歌 |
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
| A27 | 动态评论回复深层评论；另构造不存在端点、跨线程回复、自环、循环或重复关系 | 正常写入保存 object_id 和 reply_to_content_id 外键；非法归属或回复关系在提交前失败，重复请求不重复创建内容；调用方只提交业务关系描述，不传任意节点边 |
| A28 | 相同查询分别使用 none 和 context，命中聊天单侧、歌词、漫步见闻及深层动态回复 | none 不扩展其他内容节点；歌词命中默认返回所属歌词节点正文，context 另补名称与简介；漫步不扩成全部见闻、动态不补所有祖先或同级评论；两种来源统一平铺返回，诊断日志仍可区分召回路径，search 不调用重排模型 |
| A29 | 显式指定漫步对象 complete_object 单次读取；达到容量上限；另传内容引用、歌曲对象、非空 max_candidates 或文本筛选 | 合法请求只在目标对象内读取；超限自动截断，不提供翻页，不以 complete_object 模式名保证完整；非法参数组合失败；contains 不得写入或遍历 |
| A30 | 迁移有来源／无轮次的旧资料与既有画像，导出再导入；召回后撤权或对象新增内容 | 对象、内容、来源和关系映射完整，无轮次原文仍为独立文本；画像内容及维护状态保留但不补画像版本／提交回执；重新索引不改变逻辑关系；select 剔除删除／撤权内容；对象新增内容不使旧候选失败，也不自动补入，重新 search 才获取新材料 |
| A31 | 同一语料以 max_candidates=5 和 40 召回，比较融合候选与扩展内容；再调用 select | 直接候选分别不超过 5／40；关联项不占直接候选名额但计入返回容量；两路池容量可支撑请求；search 不重排，select 按独立预算选择；非法数量报错，complete_object 不使用 Top-K |
| A32 | 同一轮双方重复命中，多个歌词窗口命中同一内容节点，近期上下文已有该轮一条原始消息；用精简返回类型调用 select | 输出统一为 MemoryContentView，不含来源字段、字符区间或摘录引用；根据内容引用完成权限复核和重复节点合并，借内部消息映射只排除已有消息，保留该轮其他消息顺序、作者和时间；同一歌词内容只呈现一次，截断标记不丢失；select 无需召回路径、分数或关联原因 |
| A33 | 直接命中用户侧并补角色侧；仅用户侧随后删除或撤权；另一场景中关联内容因容量被完全省略 | 返回两项同类型候选，不含嵌套关联或召回依据；select 分别核验权限，不因起点失效连带删除仍有效角色侧；动态线程权限依赖仍生效；省略内容使结果级截断为真，但完整保留项自身截断为假 |
| A34 | 管理员配置“教主 → ilem”，不同用户查询；另输入未收录称谓并导入用户归档 | 公共别名对所有用户一致生效；未收录称谓不强制替换；归档不包含或覆盖管理员别名库，知识权限仍生效 |
| A35 | 分别输入指定歌曲点歌、按情感点歌、询问能力、普通谈歌和拒绝演唱 | 专用模型只识别演唱请求；Reply 根据原始输入及真实资源决定歌曲和唱段；能力询问和拒绝演唱不播放或自动学歌 |
| A36 | 真实调用 decision-model 判断演唱请求；另注入非法输出或调用失败 | 记录模型配置、真实结果、延迟与费用；失败明确报错，不自动切换模型或判定未请求；不能用模拟结果证明识别质量 |
| A37 | 通过歌词召回歌曲知识，但没有与资源目录的统一身份关联；另询问未知歌名 | 知识仍可用于讨论，不因缺少统一映射阻断迁移；不据知识命中宣称会唱，Reply 只能选择实际提供的资源身份，含糊目标先澄清 |
| A38 | 指定情感、歌曲及副歌并附排除条件；资源不匹配或只有部分唱段 | Reply 负责理解并遵守条件，能力事实取自演唱模块；不调用独立目标情感推断覆盖其决定，无合适资源不静默退回全曲库 |
| A39 | Reply 选择实际歌曲与唱段；另输出不存在资源或执行前资源失效 | 有效结果经编排校验后执行一次；不存在资源或资源失效明确失败，不替换歌曲；无用户演唱请求不自动播放 |

### 验收执行与待确认项

- A01—A04、A06、A09、A12—A21、A23—A33 的确定性契约必须全部通过；既有不变行为的相关回归必须通过。A07—A11 的项目场景还须跑真实知识与曲库接口，不能只测模型提示文本。A34—A39 的权限、候选约束、行动交付和错误处理须通过确定性验证；别名召回使用真实索引，演唱请求识别使用真实决策模型、选歌使用真实 Reply 完成专项评测，逐例报告误选与漏选，并纳入 A22 的质量与成本判定。
- 基准使用现有 2.2 事实开发题、自然用记忆开发题以及经期望复核的洛天依专项题；只为演唱、完整事件、关联和迁移缺口补少量用例。固定题号、历史截止点、回复模型、随机配置和最终上下文预算。避免将同一事实的变体当作独立样本。
- 记录事实正确性、自然用记忆的想起侧和克制侧、编造、演唱误触发、完整事件覆盖，及各阶段耗时、首段回复延迟的中位数和第 95 百分位、写入与读取费用。画像和演唱决策开销单列并纳入产品总成本；评测裁判成本单列。
- A22 的待确认门槛：质量相对旧实现的可接受差值、关键分项最低值、成本与延迟的目标改善幅度。PRD 明确要求基线复核后确定，因此本草案不虚构数值。实施前先补录冻结基线与这些门槛，由负责人确认；未补录时 A22 只能报告结果，不能判为通过。当前已确认：旧策略作为基线，原生 QwenRAG 作为目标。质量证据冻结在 benchmark 仓库 results/tianyi-dev：事实题综合分基线 18.4725、目标 49.1829，自然记忆综合分基线 8.7432、目标 37.1777；完整分项见该目录 targets.json。新实现使用相同冻结题目、回复模型和评分口径报告与基线及目标的差值，不混用其他模型的成绩。成本与延迟采用独立补测结果，性能样本的适用范围和剩余验收门槛须明确披露。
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
| Memory：`agent/memory/` | 写入记忆、歌曲知识存取与身份关联、别名库及查询扩展、分块与索引、关联召回、候选整理、用户画像兼容；歌曲存储与画像更新器均为内部实现 | 生成回复、推断演唱意图、决定维护时机、执行世界任务；查询聊天记录以认定轮次结束或正式材料完整性 |
| 记忆技能：`agent/skills/memory_retrieval.py`、`memory_write.py` | 从受信调用身份构造写入／召回请求，预处理时召回候选，交给回复准备阶段 | 自行排序、切片、拼关联、访问底层存储、生成记忆关键词 |
| 回复编排：`agent/handlers/stimulus/chat.py`、`proactive_speech.py` 及 `agent/processing/` | 固定输入批次和轮次身份，在回复准备阶段调用候选整理接口，再协调演唱决策与回复，登记正式消息；判断轮次结束或中断，冻结完整正式材料并持久化待写入任务 | 自行实现索引或让 Stage 调用技能 |
| 演唱决策技能：`agent/skills/cognitive/singing_decision.py` | 根据本轮输入及上下文判断用户是否请求演唱 | 开放式条件提取、检索歌曲、从记忆文本推定音频可用、写入记忆 |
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
| `select.candidates` | 零个或多个召回结果，可含重复候选；由同一回复编排收集，select 按本次 `access` 重新核验材料权限 | 第 5 节 |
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

本节所有 `*_id` 字段均为非空字符串，允许 `None` 的字段除外；不要求角色、轮次和事件标识符合 UUID 格式。公开输入与输出均不携带版本字段；索引所需修订信息只由 Memory 内部维护。时间使用带时区的 `datetime`，未知历史时间明确为 `None`，不得以导入时间冒充发生时间。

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
| `source_ref` | `Optional[MemorySourceRef]` | 整份业务输入的稳定引用；轮次、漫步报告等多材料输入必填。主动发言、单材料动态及歌曲按下述规则派生时填 `None`，不重复填写 |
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
| `DynamicReplyInput` | `thread_post_ref: MemorySourceRef`；`reply_to_ref: MemorySourceRef` | 根正文引用的命名空间必须为 `dynamic_post`；回复目标只能为 `dynamic_post` 或 `dynamic_comment`。顶层评论回复根正文；回复评论时指向直接父评论，调用方根据原始记录保证属于同一线程，Memory 校验所接纳节点的线程和关系结构 |

**说话者与记忆归属。** `speaker` 表示发言者类别，`speaker_id` 表示该类别下实际发言者的标识；`owner_character_id` 表示记忆所属角色，`subject_user_id` 表示私有内容所属用户。归属不能代替作者，不要求发言者标识等于这两个归属字段之一。例如角色乙对角色甲说的话可归角色甲记忆所有，材料填写 `speaker="character"`、`speaker_id=角色乙标识`，而 `owner_character_id=角色甲标识`。

调用方根据原始记录保证说话者类别、标识及材料正文准确，写入技能转换为 Memory 输入。Memory 只校验说话者类别的取值、标识类型与非空要求，以及两字段同时填写或同时为空等结构约束，不回查来源记录验证作者，也不通过归属字段推断或覆盖作者。动态线程所属用户不能代替评论作者。`MemoryContentView` 保留调用方提供的实际作者，使用方无需再次查询。访问范围仍由归属、可见性和原始权限决定，填写其他角色的作者标识不会改变归属或扩大权限。历史迁移由迁移适配器按预检规则核对来源与作者。

第一版普通聊天仍按用户侧和当前角色侧分块；保留独立作者字段不表示本版增加多角色会话或多方分块机制。外部助手仅在外部历史展示和事实提取输入中标注，第一版不把其原话作为公共写入材料；资料不使用虚构的“叙述者”。

**引用的用途与派生规则。** 顶层 `source_ref` 由 Memory 写入与持久化实现使用，标识整份业务输入并防止重试重复写入；文本材料的引用由来源追溯、关联补全和 `select` 使用，标识各条原始记录。例如轮次 R1 的顶层引用是 `chat_round/R1`，材料引用是其中 U1、U2、A1、A2 的消息标识；R1 标识整轮业务记录，不是某个记忆条目的标识。来源引用用于稳定身份、幂等判断与追溯，不要求 Memory 回查业务数据库；关联及 select 所需的消息映射保存在 Memory 内部。

主动发言的顶层引用从本批第一条正式消息的 `chat_message` 来源引用派生；动态正文及评论从唯一文本材料派生，调用方均填 `None`；其他文本输入显式提供业务引用。歌曲的顶层引用从 `SongMemoryMaterial.song_id` 派生为 `song/<song_id>`，调用方也填 `None`。统一后的来源引用仍参与归属校验和幂等判断。删除输入中的 `group_id`：Memory 从轮次引用、歌曲标识、漫步 `event_id` 或动态根正文引用生成对象标识，不要求调用方重复填写。旧记忆的可靠历史分组关系由迁移适配器读取原始记录并恢复，不按邻接顺序猜测。

| `kind` | 材料与组合约束 |
| --- | --- |
| `chat_round` | 顶层引用为稳定轮次；调用方保证仅在轮次正常完成或中断后写入，并提交本轮全部正式用户输入和已保存的角色回复；用户侧非空，角色侧允许为空；范围为 `user_character_private` |
| `proactive` | 调用方保证本次主动回复已完成或中断，材料只含全部已保存的角色正式消息，按正式消息顺序组织；无论单条或多条均令 source_ref=None，以第一条正式消息引用派生幂等键；定向用户的发言默认 `user_character_private` |
| `dynamic_post` | 单项正式动态正文，`dynamic_link=None`；`global` 映射为 `public`，私有动态保持原用户及角色限制 |
| `dynamic_comment` | 单项正式评论或回复；`dynamic_link` 指定根正文及唯一直接回复目标；范围为 `user_character_private`，不能因根正文公开而公开评论 |
| `song` | 只接受一份 `SongMemoryMaterial`，范围为 `public`；不同时提交歌名、介绍或歌词的文本副本 |
| `citywalk` | 顶层引用为稳定报告，`event_id` 为活动标识；文本材料按发生顺序排列 |
| `accepted_fact` | 上游业务已接纳的事实或知识陈述，顶层引用为该陈述的稳定标识；可包含用户事实、角色事实或圈内术语。用户事实默认 `user_character_private`，显式共享可用 `user_private`；公共术语可用 `public`，角色私有经历可用 `character_private`。接纳不表示 Memory 验证了真假，须保留来源和适用语境 |

Memory 内部先将歌曲资料形成身份信息、简介和歌词内容节点，再在各节点内建立检索片段；结构化歌曲表继续作为资料正本。删除独立的 `MemoryInput.song` 字段，不再定义 `SongMemoryData`，调用方无需生成歌曲正文副本。

`MemoryInput` 不包含版本参数。稳定来源用于防重复；轮次结束后的幂等写入及索引修订号由 Memory 内部维护，不要求调用方管理递增版本。第一版不因此增加通用记忆修改、事实冲突裁决或历史版本治理。用户画像直接替换，不引入版本校验。

`MemoryWriteResult` 字段：`object_ref: MemoryNodeRef` 为本次业务内容所属对象，`node_type` 必须为 `object`；`memory_ids: tuple[str, ...]` 为本次接纳的内容节点标识，至少一项，不包含对象或检索片段标识；`status: Literal["created", "unchanged"]` 分别表示新建和相同内容重试。返回结果不要求调用方保存写入版本。

一次 `write` 接纳一个业务单元，可返回多个内容条目标识；动态调用方仅填写 `DynamicReplyInput`，不传任意节点关系。内部对象和关系的建立规则见[内部关系与约束](#内部关系与约束)。

漫步材料需要区分总结与见闻：为 `TextMemoryMaterial` 增加 `citywalk_role: Optional[Literal["summary", "observation"]]` 字段；`citywalk` 输入的每项必填，其他输入为 `None`。同一活动只能接纳一份明确的活动总结；第二份不同总结须报冲突，不在第一版自动合并或覆盖。每份原始材料通过来源引用稳定定位，报告内有多项时由报告适配器提供稳定材料键，不能仅以列表下标作为身份。已有总结属于内容节点，缺失时不填占位内容。一个活动的多个报告复用同一对象；同来源材料重试幂等，不重复创建节点。

`MemorySourceRef.record_id` 由原始业务模块分配，`MemoryWriteResult.memory_ids` 由 Memory 分配，两者不相同。例如轮次 R1 包含 U1、U2、A1、A2 四条消息，一次写入产生 M1（用户侧）和 M2（角色侧）；R1 标识业务轮次，M1、M2 标识可检索的记忆条目。

##### 4. 查询与整理参数

`max_candidates` 是 `search` 的独立容量参数，不属于查询内容，不使用 `MemoryQuery.limit`。它限制排名融合后的直接候选，不限制关联材料数量；平铺后的返回项数可以超过该值，但仍受 `max_returned_nodes` 和 `max_returned_tokens` 限制。基准实现 `E:/WorkSpace/chat-memory-benchmark/benchmark-2.2/harness/bench22/systems.py` 的 `QwenRag.retrieve` 为向量与 BM25 各取 40 项、融合保留 40 项、重排后保留 10 项。新版将融合候选池放在 `search`，重排和最终数量选择放在 `select`；40／10 是基准配置参照，不是所有场景的固定验收值。检索通道的池大小由 Memory 配置及 `max_candidates` 决定，不能小于本次请求的候选数；可用记录不足时按实际数量返回。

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
| `MemoryObjectView` | `ref: MemoryNodeRef`；`kind: MemoryObjectKind`；`title: Optional[str]`；`occurred_at: Optional[datetime]` | 所属对象的基本信息；对象引用供聚合及精确查询，类型决定整理方式，标题与时间用于呈现。`ref.node_type="object"`；不携带内部版本和对象存储来源，不暴露无权访问的对象信息 |
| `MemoryContentView` | `content_ref: MemoryNodeRef`；`text: str`；`speaker: Optional[Literal["user", "character"]]`；`speaker_id: Optional[str]`；`occurred_at: Optional[datetime]` | 本次返回的非空记忆正文；`content_ref.node_type="content"`，用于定位内容节点、权限复核及内容去重。对话保留实际作者和时间，非对话资料的作者两字段均为空；不返回来源记录、存储字段或字符区间，不引入摘录标识 |
| `MemoryCandidates` | `items: tuple[MemoryCandidate, ...]`；`truncated: bool`；`truncation_reasons: tuple[Literal["node_limit", "token_limit"], ...]` | 单次召回候选及容量截断状态，无分页、不回显请求。未截断时原因元组为空，截断时至少有一个原因；空结果也可能因容量截断而产生，不能当作无命中。普通 Top-K 数量选择不算截断，不表示遍历全库 |
| `MemoryCandidate` | `object: MemoryObjectView`；`content_kind: MemoryContentKind`；`materials: tuple[MemoryContentView, ...]`；`truncated: bool` | 本次返回的一个内容节点，不区分直接命中与关系扩展。材料非空且属于同一节点，通过材料中的 `content_ref` 定位，该节点属于 `object.ref`；`truncated` 只表示该节点自身正文被容量截短，不表示其他节点缺失。重复节点允许出现在列表中，由 select 合并 |
| `SelectedMemories` | `items: tuple[SelectedMemory, ...]`；`excluded: tuple[ExcludedMemory, ...]`；`token_count: int`；`source_truncated: bool` | 去重重排后的材料、未选原因及序列化后的实际 token 数；空结果允许，token 数为非负整数；任一输入召回结果被截断时 `source_truncated=True`，不能因整理而丢失该事实 |
| `SelectedMemory` | `object: MemoryObjectView`；`materials: tuple[MemoryContentView, ...]`；`source_truncated: bool` | 一个对象范围内整理后的非空正文材料，可来自多个内容节点，每项保留自己的 `content_ref`。不再额外返回可从材料推导的引用列表；参与该单元的任一候选被截断时保留标记 |
| `ExcludedMemory` | `content_ref: MemoryNodeRef`；`reason: Literal["duplicate", "already_in_context", "irrelevant", "budget", "access_revoked", "unavailable"]` | 内容引用与未选原因；`unavailable` 表示内容已删除或不存在，不附带失效正文 |

直接命中和关联扩展统一平铺在 `MemoryCandidates.items` 中，不使用嵌套候选类型。例如命中用户侧后补齐角色侧，返回同属轮次对象的两个 `MemoryCandidate`；select 按对象组织材料，不需要知道哪一侧先命中。`evidence`、关联 `reason` 不进入公共返回契约；召回通道、名次、分数、扩展原因与直接候选计数由 Memory 诊断日志记录，供 benchmark 和故障定位使用，不作为 select 的输入或来源加权依据。

返回字段按实际使用方保留：`MemoryCandidates` 仅提供候选与截断状态；编排层自行持有本次 `access`、`query`、`max_candidates`、`association`，诊断日志需要时由调用处记录。结果不回显这些参数，也不额外返回可由 `truncated` 推导的 `complete` 字段。

`MemoryContentView.content_ref` 定位实际内容节点，用于权限复核及内容去重；`MemoryCandidate.object` 表示所属业务对象，用于同轮／同歌曲／同事件合并；`materials` 提供模型使用的正文、说话者及时间。三者语义不同。内容引用只保存在材料中，候选和关联项不重复保存，最终结果不再生成冗余的 `content_refs` 列表。`ExcludedMemory.content_ref` 是无正文的排除记录唯一定位信息，仍需保留。

`MemoryMaterial` 是写入原始材料，`MemoryContentView` 是读取正文，两者不共用类型。公开结果不区分完整内容与内部选取的正文范围；歌词分片、来源字段和原文位置都留在 Memory 内部，不返回检索片段或摘录引用。一个对话内容节点可以对应多个按原始消息顺序排列的 view，每项保留该消息的正文、作者和时间；这些 view 共用同一个 `content_ref`，不能因引用相同就误删同一轮的不同消息。`group_id` 被对象引用替代，不维护第二套分组语义。

单次召回不提供续页机制。检索返回容量由配置 `max_returned_nodes`、`max_returned_tokens` 控制，均为正整数；前者限制实际返回的直接及关联内容项数，后者限制序列化后的总 token 数，包含对象标签、作者及截断标记。按回复模型配置的分词器计量。不同候选重复携带的正文按实际返回体积计数，不在 `search` 中执行语义去重。

`context`、`complete_object` 达到上述上限时自动截断，正常返回 `truncated=True` 及具体原因，不抛容量异常。截断只影响返回材料，不修改持久化正文或分块方式。细则如下：

1. `context` 先按融合名次处理直接候选正文，再按同一候选顺序补关联。单个候选的关联优先级为：同轮另一侧；动态根正文、直接父项、角色直接回复；歌曲名称与简介；漫步总结。同类多项按发生时间、稳定来源顺序、内容标识排序。采用确定顺序，不调用重排模型。完成扩展后统一返回相同结构的内容项；不同路径重复获得同一内容时允许保留重复项，由 `select` 去重，召回路径只记录在内部诊断日志中。
2. 节点数量不足时停止加入后续内容项；文本容量不足时保留当前材料能容纳的最长原文前缀，再停止后续材料。单个节点超限同样截短，由 Memory 内部记录并处理正文边界，不生成替代总结、不返回字符区间。文本和作者保持对应；剩余容量连标签与非空正文也容纳不了时，省略该项。无论省略的是直接命中还是关联内容，均只设置结果级 `truncated=True` 和容量原因；若保留的某项正文也被截短，再设置该项 `truncated=True`。省略关联项不改变其他完整内容项的标记。标记只描述容量，不泄露未授权内容的数量或正文。
3. `complete_object` 仅显式指定漫步对象，不经过相关性 Top-K。按发生时间升序，未知时间置后，再按稳定来源顺序、内容标识逐项读取，直接构造统一的内容项列表，不附带召回来源标识；超过节点或文本上限按同一规则截断。`complete_object` 表示请求范围，不承诺每次都能完整返回。无容量截断时返回 `truncated=False`；是否为完整对象请求由发起查询的编排层掌握，不通过返回值重复声明模式。
4. 容量允许时保留完整轮次；关联扩展超限时允许出现部分轮次或部分正文，但必须标明截断，不能将其描述为完整对话。这是对原“容量不足即失败／完整轮次不可截断”设计的明确调整。`select` 与回复编排必须保留不完整信息。
5. 同一数据、配置、权限和查询应产生确定的截断边界。调用方若需其他部分，应缩小问题或按具体内容重新查询；重复同一请求不会自动位移，不承诺翻页读完。`none` 不作关联扩展，其异常容量情况仍明确失败；本节自动截断规则专用于 `context` 与 `complete_object`。

容量裁剪前先判断访问权限；无权内容不计入返回额度。单次请求内的索引与正文一致性由 Memory 内部保证；`select` 使用前通过材料引用复核当前权限和记录存在性，不比较公开版本，不因新增关联内容拒绝原有候选。

##### 6. 用户画像数据

| 类型 | 字段及类型 | 含义及范围 |
| --- | --- | --- |
| `UserProfileSnapshot` | `user_id: str`；`description: str` | 用户画像快照；未设置画像时描述为 `""`。画像仍按用户存储，不新增角色维度 |
| `ProfileHistory` | `summary: str`；`recent_conversation: tuple[str, ...]` | 更早对话摘要及按时间排列、已带说话者标签的近期对话文本；沿用现有画像更新器输入，两者均可为空 |
| `ProfileProposal` | `user_id: str`；`description: str` | 用于完整替换当前画像的目标描述，非空白；无变更由 propose 返回 `None`，不以空提案清空画像 |
| `ProfileCommitResult` | `status: Literal["updated", "unchanged"]`；`profile: UserProfileSnapshot` | 分别表示本次实际替换或持久化内容已相同；返回本次事务确认的画像，不携带版本和批次回执 |

##### 7. 接口行为、访问检查与失败语义

**访问检查。** `MemoryAccess` 只指定本次调用对应哪个角色和用户，不是任意读取许可。技能从既有 `SkillInvocation` 构造它，Memory 检查角色存在性及记录归属。公共知识允许按 `public` 范围读取；角色私有记录要求角色匹配；`user_character_private` 要求角色、用户均匹配，`user_private` 只要求用户匹配。`write` 的 `owner_character_id` 必须匹配 `access.character_id`；两种用户私有内容还要求 `subject_user_id=access.user_id` 且非空。普通聊天及旧数据默认保留用户与角色双重隔离；不得自动把它们提升为跨角色共享。`user_private` 必须由接入业务明确选择，读取权限不意味着其他角色获得修改原角色记录的权限。画像的用户标识必须与 `access.user_id` 一致，角色不参与画像存储键。

动态读取另按当前原始记录检查：正文必须存在且可见；私密角色动态还要求作者角色匹配；评论必须已发布且属于当前用户线程。依据为 `DynamicStore.read_thread`（`server/src/infrastructure/persistence/database/services/dynamic_store.py`，读取用户和角色可见的动态线程）的既有规则。Memory 通过注入的动态读取适配器复用这些规则，分别检查命中项和扩展项，不能仅依据索引中的可见性副本。此处检查的是对记忆正文的读取权限，不涉及对某种 Context 对象的访问。查询过滤及候选正文均不能扩大访问范围；select 以本次显式传入的 `access` 复核权限，不依赖候选回显调用身份。

**写入。** 调用方负责业务接纳条件：判断轮次正常完成或中断，收集完整正式材料并排除草稿，保证来源、说话者及消息归属与原始记录一致。新通话文本和通话总结不得由调用方改写 `kind` 后提交；既有通话事实仅允许按迁移规则处理。Memory 校验输入类型、必填字段、来源命名空间与种类组合、材料结构、写入归属及权限，并检查内部关系引用目标与约束；不读取聊天记录或轮次状态，不判断业务记录是否正式提交，不验证输入是否遗漏了原始消息，也不新增 `finished` 或正式状态证明字段。同一来源、相同内容重试幂等，同标识不同内容报冲突。聊天材料按双方分别合并为至多两个条目，用户侧非空、角色侧可空。调用方不得在轮次未结束时写入或先将单条用户消息建立为独立记忆；原始消息与轮次的对应关系、结束状态及冻结材料由回复编排持久化，重试使用相同身份与材料。成功返回表示本次输入的内容可检索；索引失败传播异常，已成立的原始事实不回滚，具体提交顺序见“数据模型与一致性”。

**召回与扩展。** `search` 执行权限过滤、低成本召回和确定关系扩展，不做语义去重、模型重排或最终回复预算选择。底层同一索引标识的排名融合不属于内容去重。模式如下：

| `association` | 输入要求 | 返回范围 |
| --- | --- | --- |
| `none` | 普通文本或精确对象过滤 | 只返回直接命中节点的正文及对象基本信息，不加载其他内容节点。聊天单侧节点本身包含该侧所有消息；该模式不关联、不实施本节的自动截断 |
| `context` | 普通文本或精确对象过滤，默认值 | 在容量内返回直接命中与下表规定的必要上下文，超限自动截断并标记；扩展不受命中文本或日期过滤再次裁掉，但逐节点受权限限制 |
| `complete_object` | `max_candidates=None`，`query.object_ref` 必填且对象类型为 `citywalk`，`text=""`，`song_id`、`event_id`、日期边界均为空；`kinds` 为空或仅含 `citywalk` | 请求该对象的全部可访问内容节点；超出返回容量则自动截断并标记，不分页；不沿对象间边遍历。其他对象类型本版报 `ValueError`，不自动改为 `context` |

下表定义容量允许时的目标扩展范围；超过上限时统一按第 5 节截断，不以表中的“完整”“全部”否定截断契约。

| `context` 命中对象／内容 | 扩展规则 |
| --- | --- |
| 对话轮次任一侧 | 补同轮另一侧全部正式内容；单侧中断轮次只返回已有侧 |
| 主动发言 | 只返回本次正式发言 |
| 歌曲身份信息、简介或歌词 | 命中歌词时默认返回所属歌词内容节点的整段正文，并补歌名／别名及简介；只命中名称或简介时不额外加载歌词。返回仍受容量限制；上传者与歌手按已存简介资料呈现 |
| 漫步见闻 | 补活动标题、时间及已有总结；不补同活动所有其他见闻，不生成缺失总结 |
| 漫步总结 | 返回总结与活动基本信息；不自动展开全部见闻 |
| 动态正文 | 只返回正文，不加载评论 |
| 动态评论或回复 | 补根正文、直接回复目标，以及指向命中项的当前角色直接回复；与根正文重合的父项只定位一次。不补同级评论，不继续展开新增材料的回复 |
| 独立事实、迁移保留的独立文本 | 返回自身正文及必要的作者、时间，不公开来源定位字段，不推导人物关系或事实关联 |

深层回复不会把路径上的全部祖先带回，也不需要无界寻找“整棵树的根”。原始父项被删除或撤权时，先按原始权限规则处理命中项及可返回补充项，不暴露失效正文；只有无法解释的存储悬空才视为数据错误。所有模式均不沿 `contains` 或未来人物／作者关系跨对象扩展。扩展范围内缺少允许缺失的总结时不虚构内容；应有内容缺失或无法解释的关系悬空明确失败，不能冒充资料本来为空。

常规聊天使用 `context`，正常容量下补齐轮次；超限按明确的截断契约处理，不能静默当作完整轮次。漫步其他相关见闻由同一查询的独立召回产生候选；其相关性由后续 `select` 判断。精确歌曲／事件业务标识过滤会返回对象引用；请求完整漫步时可将该引用用于同一 `search` 接口的 `complete_object` 模式，无独立读取对象接口。

**整理。** `select` 只整理传入候选，不重新召回、不更新长期记忆，也不要求调用方附带原查询或版本令牌。按下列顺序处理：

1. 从平铺内容项的材料 `content_ref` 收集节点，按本次 `access` 分别核验存在性与当前权限，核对所属对象及内容类型；身份或结构不一致明确报错。已删除或撤权的内容剔除，分别记录 `unavailable`、`access_revoked`，不返回其正文或不可见对象信息。某项失效不因它曾是召回起点而连带删除其他仍有效内容；其余内容是否有用由后续重排判断。动态仍须按原始线程规则检查根正文、评论归属和发布状态等权限依赖，不能把独立核验误解为忽略线程权限。对象信息也在返回前核验可见性。
2. 按 `object.ref` 聚合同对象候选，再按 `content_ref` 合并同一内容节点的重复命中；不同歌词窗口命中同一歌词节点时只整理一份该节点正文。Memory 根据内容引用读取内部的有序材料及来源映射，与 `context.present_source_refs` 比较，排除已在近期上下文中的原始消息，保留不同消息、原始顺序及尚未出现的另一侧；不对调用方返回的文本做字符串定位，也不要求调用方提供来源字段或字符区间。同一节点内多个消息 view 作为有序正文组织处理，不能按引用相同直接删除后面的消息。重新读取仅用于组织已命中节点，不增加候选或重新召回；已发生的容量截断保持有效，不因读取内部正本就自动恢复全部正文。
3. 依据当前回复任务和上下文重排，不根据直接命中或关联来源加权，执行 `budget` 的材料数量与 token 限制。同轮返回材料作为一个单元，预算不足时整体排除，不再次截短；已有部分轮次仍保留截断标记。关联材料被撤权后若仍可使用剩余正文，不得宣称关系已完整补齐。
4. 汇总 `excluded` 和截断状态；`SelectedMemories.source_truncated` 保留任一输入召回被截断的事实，单元内标记仅按参与内容项自身的截短状态传播；完全省略的节点由结果级截断状态提示，不凭空归因到某个对象或保留项。编排层结合自己保存的查询模式、截断标记和排除结果说明呈现范围，不能把裁剪后的结果宣称完整。空候选返回空结果，但不得丢失输入截断状态。

新评论、新见闻等只增加对象成员，不修改原有内容节点；它们不会使已返回候选自动失效，也不会由 select 自动补入。需要最新关联范围时，由编排发起新 search。第一版不支持覆盖既有记忆正文，因此不建立“候选版本过期”协议；索引与正本不一致仍由 Memory 内部检测并明确失败，不能以删除公开版本为由忽略内部错误。回复取消或批次改变时，由编排丢弃不再适用的候选。

**画像。** `get_user_profile` 直接读取既有画像存储。`propose_user_profile` 只生成提案，无变更返回 `None`，不表示清空画像。`commit_user_profile` 将当前画像完整替换为所给提案；在单次数据库事务内读取当前持久化描述并比较，相同则不写入且返回 `unchanged`，不同则替换并返回 `updated`，不只依据可能过期的内存副本。比较使用画像生成阶段既有的规范化结果，不再调用模型改写提案。持久化适配器按用户串行完成比较和写入，避免两个相同提案并发时都按旧值重复写入；不需要公开版本号或提交操作标识。

提交不接受维护批次标识、不校验画像版本。并发提交以数据库实际写入顺序为准，最后一次成功写入生效；旧提案在其他提案之后再次提交时，也按替换语义执行。内容幂等只表示“当前内容相同则跳过”，不承诺识别历史上已执行过的操作或防止旧提案覆盖新画像。维护任务的调度与进度仍归维护模块管理。成功后以返回快照刷新调用方内存画像，后续读取以持久化值为准。

**失败。** 字段类型不符抛出 `TypeError`；非法枚举、空标识、无效字段组合或容量参数不合法抛出 `ValueError`；`context`、`complete_object` 的实际返回内容超限按上述规则截断，不视为参数错误；显式写入、画像操作及精确读取无权访问的对象抛出 `PermissionError`。普通召回中的不可见记录直接排除；精确目标不存在时也以 `PermissionError` 返回，保持现有动态读取的不区分语义。拟新增 `MemoryConflictError` 表示来源内容冲突，`MemoryIndexNotReadyError` 表示所需索引未就绪；均在 `agent/memory/contracts.py` 定义并向调用方传播。存储及模型异常按原异常传播，不新增自动回退；容量截断是已规定的正常返回行为，其他错误不得伪装成截断成功；保留下一节明确的画像生成兼容行为。

第一版不提供通用事实提取、可唱目录查询、直接向量写入或使用历史记录接口。`search` 不决定唱歌或表达方式，`select` 不引入独立注意力模型。

空文本精确读取歌曲时（song_id 或指向歌曲的 object_ref），直接候选按简介、名称及别名、歌词的顺序取得，max_candidates=1 选择简介；缺少可选歌词时跳过。none 只返回选中节点，context 再按既有规则扩展，不将该上限解释为最终返回节点数。该组合不是第一版主调用场景，但默认行为固定。

主动回复在完成或中断后，由回复编排收集该批次已保存的正式消息，按正式顺序一次 write；首条正式消息标识同时作为派生来源的标识，其余消息各自来源不丢失。没有正式消息不写入。重试复用已确定的批次材料和首条标识，不新增发言批次编号，也不按同日或相邻时间合并多次主动回复。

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
- 拟新增 `SingingDecisionSkill.decide`（`agent/skills/cognitive/singing_decision.py`，识别本轮用户是否请求演唱）接收本轮用户输入及必要的近期上下文，返回 `wants_singing: bool`。决策模型不选择歌曲、唱段或情感，不判断资源是否可用，也不生成回复正文。字段非法或调用失败明确报错，不伪装成没有演唱请求。
- `ReplySkill`（`agent/skills/cognitive/reply.py`，生成回复及表达决定）接收整理后的记忆、演唱请求判断和当前角色的实际歌曲资料，负责理解指定歌曲、情感、唱段及排除条件，决定本次是否演唱以及具体歌曲、唱段。是否可唱以演唱技能查询结果为准，不能由生成模型猜测。

#### 回复规划与歌曲候选

回复规划阶段（`topic_planner`）替代当前 `ChatReplyHandler._generate_reply`（`agent/handlers/stimulus/chat.py`，准备普通聊天回复材料）中 `topic_extractor` 的位置。它是编排职责，不新增每轮必调用的关键词提取模型。旧 `TopicExtractionSkill`（`agent/skills/cognitive/topic_extraction.py`，同时提取查询词和 `sing_attempts`）的联合提取路径退出主链；记忆召回移至输入预处理。

1. 汇集本轮输入、近期对话及预处理召回结果，调用 `Memory.select` 重排、去重并控制预算，确定最终交付的记忆。
2. 调用独立决策模型，仅判断用户本轮是否请求天依演唱。讨论歌曲、询问能力或明确拒绝演唱均不等同于请求立即演唱。判断结果不是最终演唱计划。
3. 准备当前角色真实可唱歌曲、简介、情感标签和有效唱段，连同原始输入、必要上下文、最终记忆及请求判断交给 Reply。歌曲资源候选独立于记忆预算保存，不能因相关正文被 select 淘汰而丢失实际能力事实。能力询问即使 `wants_singing=false` 也应提供相关资源查询结果。
4. Reply 统一理解诉求并生成最终回复和演唱决定：不演唱、演唱具体资源歌曲及唱段，或明确点歌但未学会而请求学歌。回复编排校验结果并执行，不能再依据“有歌名但无唱段”自动推导学歌请求。能力询问不自动播放或学歌。

候选准备不新增关键词提取模型：本轮准确歌名和现有资源名称可直接匹配；歌词、近似表达及圈内术语复用 Memory 检索；“这首”“刚才那首”由 Reply 根据近期对话理解。随机或按情感点歌从真实曲库取得候选，不要求输入出现歌名。未识别的歌曲名保留原始表达，由 Reply 理解；无法确定时澄清，不编造资源身份。

第一版保留歌曲知识库和演唱资源目录两套来源，不承诺从 Memory 歌曲对象或歌曲知识 ID 自动定位演唱资源。知识命中只能提供讨论资料；实际演唱输出必须引用提供给 Reply 的资源目录歌曲和唱段。不能唯一确定用户所指版本时先澄清，不仅凭同名强行对应。统一歌曲数据来源及学歌后能力关联属于远期目标，不新增映射公共接口或歌曲可唱字段。

随机或情感点歌由 Reply 决定具体歌曲和唱段，不再由专用决策模型选择情感。保留现有歌曲情感标签及学歌后的标注流程；标签只辅助选择，不限制 Reply 对开放式情感、交流目的和排除条件的理解。聊天时独立调用 `SongEmotionTagger.infer_target_tags`（`agent/skills/expression/singing/emotion.py`，当前推断目标情感标签）及旧 `SingingSkill.select`（`agent/skills/expression/singing/skill.py`，当前随机选歌选段）的自动选歌路径退出主链，避免覆盖 Reply 决定。

Reply 应遵守指定歌曲、唱段及明确排除条件；缺少合适资源时说明或澄清，不能静默退回全曲库。只有部分唱段时按实际范围回答能力，知道歌词不等于会唱。近期避免重复只是偏好，不能覆盖用户明确要求。执行计划在 Reply 输出校验完成后固定；非法资源身份报错，资源失效明确失败，不临时换歌。继续复用 `SingHandler`（`agent/handlers/action/sing.py`，执行演唱行动）和音频渲染链。

**Reply 的演唱输入输出契约。** 以下类型拟放在 `agent/skills/contracts.py`，仅用于回复与技能编排，不进入 Memory 契约。

| 类型／参数 | 字段与约束 |
| --- | --- |
| `SingingResourceCandidate` | `song_id: str`、`title: str`、`description: str`、`emotion_tags: tuple[str, ...]`、`segment_ids: tuple[str, ...]`；song_id 使用当前角色资源目录身份，非空；segment_ids 是实际校验可用的非空唱段标识，当前实现仍以唱段描述作为标识 |
| Reply 的新增输入 | `wants_singing: bool`；`singing_candidates: tuple[SingingResourceCandidate, ...]`；`recent_sung_segments: tuple[tuple[str, str], ...]`，每对分别为资源歌曲和唱段标识。原始本轮输入及近期上下文继续由现有参数提供，不预先丢弃情感、指代或排除条件 |
| `ReplySingingDecision` | 判别联合：`kind="no_sing"` 不含歌曲字段；`kind="sing"` 必含 `song_id: str`、`segment_id: str`，且必须出自所给候选；`kind="request_learning"` 必含 `song_name: str`，表示用户明确点歌的非空待学习名称，不伪装成已有资源 ID |
| Reply 的本轮结果 | 既有有序文字草稿及一个 `ReplySingingDecision`。一次回复至多一个演唱决定；`wants_singing=false` 时只允许 no_sing。文字可回答能力或请求澄清；请求学歌必须有明确点歌依据，不能由无唱段自动推导 |

第一版由演唱技能枚举当前角色目录并复核全部候选的有效唱段，准备上述精简资源资料，不传完整歌词曲库，也不先随机抽取少量歌曲而宣称其余不会唱。无有效唱段的目录项不作为可唱候选；Memory 知识是否命中不影响资源候选的完整性。输入超过 Reply 模型容量时明确失败，不静默截断曲库后声称无法演唱；实施前以部署曲库核对该容量。候选为空表示当前没有可用资源，不表示不存在歌曲知识。

现有 Reply 的预置 sing_plan 参数及只输出歌名的演唱标记协议需要在本次迁移中替换，使解析器读取明确的歌曲和唱段决定。同轮文字与演唱决定完成解析和校验后，再由编排将实际唱段歌词补入演唱行动，按文字在前、演唱在后的顺序交付；不重复注入旧预选计划。无演唱请求时可保留原有纯文字流式交付。含演唱请求的本轮先完成结果校验再交付，避免已发文字与最终决定不一致。

第一版普通点歌链以明确用户演唱请求为播放前提；没有请求时 Reply 可以讨论歌曲、回答能力或询问用户是否想听，不自动播放。主动回复不把内部提醒当成用户请求，不在本次重构中新增自主演唱策略；通话的音频执行能力不扩大。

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

第一版不定义通用 `MemoryRelation`，不创建关系表。层次关系只保存子节点上的父引用：内容的 `object_id` 指向对象，片段的 `content_id` 指向内容；不同时维护父节点上的子标识列表。反向查询通过外键索引完成。

动态评论的 `reply_to_content_id` 自引用内容表：顶层评论指向线程正文，回复评论指向直接父评论。评论必须有回复目标，非评论必须为空；目标必须存在、属于同一线程且类型为正文或评论，禁止自环和循环。外键保证端点存在，内容类型、同线程及无环约束由事务内校验完成。原始目标尚未接入 Memory 时，由调用方先按接纳范围和权限接入，不创建占位正文。目标原始身份由调用方保证，Memory 只核验已接纳节点的结构。

对象类型与内容类型必须匹配；每个内容恰属一个对象，每个片段恰属一个内容。根正文通过对象内唯一 post 定位，直接父项通过自引用定位，直接回复通过自引用的反向索引查找。同轮双方和歌曲资料通过 object_id 查询，再按内容类型选择。association 的返回范围和容量规则不变，不因可遍历外键而增加祖先、兄弟或通用多跳。

外键不授予访问权；对象与内容分别检查权限。新增内容不得改变已有内容的归属。第一版不实现 contains 或其他跨对象关系；迁移遇到不能表达的关系必须报告，不静默丢弃。删除使用显式事务检查，不依赖级联删除掩盖评论引用或来源映射残缺。

#### 持久化与一致性保证

核心记忆存储只保留四张表：memory_objects（对象）、agent_memory_records（内容）、memory_chunks（检索片段）、memory_sources（业务输入接纳记录）。复用现有内容与片段表演进，不再新增另一套并行正本。不单独创建材料表、关系表、索引代际表或迁移批次表；既有歌曲资料和用户画像存储不计入这四张核心表。

SQL 适配拟放在 `infrastructure/persistence/memory/`，由统一 MemoryStore 封装读写；不拆 MemoryWriteStore／MemoryReadStore。Memory（`agent/memory/`）负责结构规则、权限、分块和索引协调。向量由 Chroma 适配器保存；技能不直接使用表或向量集合。表结构升级由数据库初始化／迁移入口执行，不由每次实例化 Memory 隐式变更数据库。

以下为字段草案，实施时可调整 SQL 索引名称，不得改变约束。标识为非空 TEXT，枚举为受约束 TEXT；INTEGER 表示整数；JSON 表示结构化字段；时间使用 UTC 的带时区 ISO 8601 TEXT。除标注可空外均非空。内部配置摘要和输入摘要不进入公共接口，不引入调用方版本号。

##### 对象表 memory_objects

| 字段 | 类型 | 含义及约束 |
| --- | --- | --- |
| id | TEXT，主键 | 稳定对象标识，不因索引重建改变 |
| kind | TEXT，MemoryObjectKind | 轮次、主动发言、歌曲、漫步、动态线程等 |
| source_namespace、source_record_id | TEXT | 对象业务身份；如漫步活动、动态根正文，与某次写入报告／评论身份不同 |
| owner_character_id | TEXT | 接纳对象的角色标识 |
| subject_user_id | TEXT，可空 | 用户私有范围的所属用户 |
| visibility | TEXT，MemoryVisibility | 对象信息访问范围，不替代内容权限 |
| occurred_at | TEXT，可空 | 对象发生时间，未知历史时间为空 |
| created_at | TEXT | Memory 首次建立对象的时间 |

唯一约束为 (owner_character_id, source_namespace, source_record_id)。对象不保存总结正文、子内容列表或写入批次列表。角色／用户／发生时间建立查询索引。

##### 来源表 memory_sources

| 字段 | 类型 | 含义及约束 |
| --- | --- | --- |
| id | TEXT，主键 | Memory 内部接纳记录标识 |
| owner_character_id | TEXT | 本次接纳的角色标识 |
| source_namespace、source_record_id | TEXT | 本次业务输入的稳定身份，如轮次 R1、报告 Report1、评论 C1 |
| input_kind | TEXT，MemoryInputKind | 本次输入类型；历史转换保留对应语义，不新增迁移 kind |
| object_id | TEXT，外键 → memory_objects.id | 本次输入所属对象；一次输入不跨多个对象 |
| input_hash | TEXT | 完整规范化输入的 SHA-256 摘要，包含归属、权限、有序材料及回复目标等影响结果的字段 |
| created_at | TEXT | 本次输入接纳时间 |

唯一约束为 (owner_character_id, source_namespace, source_record_id)。摘要规范固定字段顺序、UTC 时间表达，保留正文及材料顺序；规范变更随数据库迁移处理。每个对象可接纳多个来源，每个来源可生成多个内容。来源不是原文材料副本，不存完整 payload、内容 ID 列表或聊天待写入任务。其存在只代表正本事务已提交，不能代表索引完成。角色与对象归属须一致。为内容表的复合外键增加 (id, object_id) 唯一约束。

##### 内容表 agent_memory_records

| 字段 | 类型 | 含义及约束 |
| --- | --- | --- |
| id | TEXT，主键 | 稳定记忆条目标识 |
| object_id | TEXT，外键 → memory_objects.id | 唯一所属对象；替代 part_of 边 |
| source_id | TEXT，外键 → memory_sources.id | 创建该内容的业务输入；其 object_id 必须与本行一致 |
| content_kind | TEXT，MemoryContentKind | 用户侧、角色侧、歌词、简介、见闻、评论等 |
| position | INTEGER，非负 | 在本次来源生成内容中的稳定顺序；(source_id, position) 唯一 |
| owner_character_id、subject_user_id、visibility | TEXT，其中 subject_user_id 可空 | 内容自己的访问范围；公共动态对象下可以有私有评论 |
| content | TEXT | 可返回的正文，非空白；用户侧／角色侧分别拼接保存 |
| material_map | JSON，有序数组 | 每项含 source_namespace:str、source_record_id:str、position:int（输入内顺序）、speaker:str或null、speaker_id:str或null、occurred_at:str或null、start:int、end:int；区间为正文内左闭右开的 Unicode 字符位置。不再保存一份材料正文 |
| reply_to_content_id | TEXT，可空，自引用 → agent_memory_records.id | 仅动态 comment 非空；不能跨对象或指向自己 |
| occurred_at | TEXT，可空 | 内容发生时间，未知历史时间为空 |
| index_state | TEXT，pending／ready | 该内容全部片段的两路投影是否就绪；不能仅凭片段条数推断完成 |
| index_config_hash | TEXT，可空 | 已完成索引的配置摘要；未完成时不作为可用凭证 |
| created_at | TEXT | 内容首次保存时间 |

object_id、source_id、reply_to_content_id 以及权限过滤字段建立索引。可通过 (source_id, object_id) 复合外键保证来源与对象一致。单例内容按对象类型约束：轮次每侧最多一项、歌曲各字段最多一项、动态 post 唯一；不可统一限制 (object_id, content_kind) 唯一，因为见闻和评论允许多项。材料映射仅服务追溯、作者呈现及已确认的 select 消息去重，不核验业务记录是否正式；不新增材料实体或 excerpt_ref。

歌曲结构化表仍是歌曲资料的权威正本，内容正文及材料字段定位是 Memory 内部派生呈现，不成为第二个可独立修改的资料入口。内部材料映射可为歌曲增加 field:str 定位资料字段；不复制业务库全文到单独材料表。

##### 片段表 memory_chunks

| 字段 | 类型 | 含义及约束 |
| --- | --- | --- |
| id | TEXT，主键 | 稳定检索片段标识，同时用作 Chroma 记录 ID；同配置重试不重复 |
| content_id | TEXT，外键 → agent_memory_records.id | 片段所属内容；不得设置单列唯一约束 |
| position | INTEGER，非负 | 同一内容内的片段顺序；(content_id, position) 唯一 |
| start_offset、end_offset | INTEGER | 所属正文中的左闭右开字符区间，满足 0 ≤ start < end ≤ 正文长度 |
| chunk_text | TEXT | 可重建的检索文本，非空白，不是另一份正文正本 |
| term_counts | JSON | BM25 分词后的词频映射，键为词、值为正整数 |
| token_count | INTEGER，非负 | 关键词分词数量，与 term_counts 一致，不是模型 token 计费数 |
| index_config_hash | TEXT | 模型、维度、分词和切片规则的配置摘要 |
| index_state | TEXT，pending／ready | 本片段向量和关键词投影是否就绪 |

片段表不保存向量数组；Chroma 通过 id 关联，元数据仅作为过滤副本，正文、当前权限及就绪状态以 SQL 为准。配置由一份持久索引清单保存（JSON 文件，含 schema_version、embedding_model、dimensions、tokenizer_version、chunker_version、vector_collection、config_hash），由启动／重建工具与 SQL 中摘要核对。不建代际表，不实现在线多代切换。切片规则变化可以重新分配片段标识，不改变对象、来源和内容身份；重建在停用新检索状态下执行，清除旧片段投影后完整核对。

##### 写入与检索配合

一次 write 创建一个对象及多个内容，或给已有对象追加本次来源的多个内容。来源记录、必要的对象、全部内容及外键／回复引用在同一 SQL 事务提交。唯一来源约束处理并发：相同输入复用同一来源及结果，不同 input_hash 明确报冲突。索引失败后使用同一输入重试，从 source_id 找到原内容继续构建，不重复建对象或内容。

随后写入片段、生成向量，以片段 ID 幂等写入 Chroma；向量成功后提交关键词投影及片段就绪状态，全部片段完成后将内容标为 ready。SQL 与 Chroma 不承诺原子事务；向量成功而 SQL 提交失败时重试同一 ID。检索命中片段后经 content_id 读取完整内容，再经 object_id 按 association 规则读取同对象资料；评论沿自引用扩展。存在相关范围未就绪内容时明确失败，不返回伪造的空结果。来源接纳成功不等于 write 成功，只有本次全部内容可检索才返回成功。

迁移进度、逐来源映射、输入摘要和未决记录写入可复核的结构化报告，不增加迁移批次表。#483 实现轮次、主动发言和事实使用的四表闭环；动态自引用字段在此给出完整结构草案，业务接入和关系校验验收仍归 #488。

原始聊天、动态及活动报告仍归其原模块所有；歌曲知识正本及其更新入口归 Memory 管理，外部采集模块保留采集证据与解析职责。Memory 不成为修改动态、发送消息或修改可唱曲库的入口。动态等独立内容的正式记录与待索引来源登记在同一 SQL 事务中提交；聊天则由回复编排将轮次结束状态、冻结材料与待写入登记原子提交，逐句正式记录只保存原文和轮次关系，避免进程退出导致漏写或提前索引单句。轮次状态、消息归属和恢复调度属于聊天业务存储，不由 Memory 建表或查询；Memory 持久化收到的材料及来源映射。索引不是事实正本。

一次 `write` 先校验输入结构、来源标识格式、归属和权限，原子持久化来源及内容，再构建向量及关键词投影，最后标记对应索引配置就绪。跨 SQL 和向量存储不承诺原子事务。失败记录来源及索引配置摘要并向上抛出，不删除已成立业务事实；不自动忽略向量失败、切成纯关键词或重走旧路径。后续由调用方用冻结材料显式重试写入，或由运维修复从 Memory 持久化正本重建索引，幂等收敛；重建不依赖查询原始聊天记录。

查询核对内容及索引配置摘要，拒绝使用不匹配的旧投影；涉及当前授权范围的未完成索引时明确报告索引未就绪，不假装查询完整。启动检查索引清单、模型维度和分词版本；不一致需显式重建。整库未就绪不能启用新记忆业务。取消发生在正本提交前可中止，提交后保留事实与未就绪状态；不把取消标为成功。

### 预处理与回复准备的衔接

输入预处理完成文本理解后，调用记忆检索技能执行 `search`，将候选放入该次处理结果，输入身份和查询信息由编排层保存；候选自身不重复保存请求参数或版本。连续多条输入在一次回复批次中汇合；回复准备阶段收集全部有效候选，并以最终话题、近期对话和画像调用 `select`。必要时可以对合并后的话题再做一次召回，但这不是每条输入的必经额外模型调用。演唱决策在同一准备阶段按“回复规划与歌曲候选”执行，Reply 接收整理后的记忆、画像、必要的能力事实及演唱请求判断，并形成具体演唱计划。主动发言和通话没有同样的文字预处理时，由各自编排依次调用召回和整理，不能把两步重新隐藏进 `search`。

### 各来源接入时点

**普通聊天。** `ChatReplyHandler`（`handlers/stimulus/chat.py`，按到期批次生成回复）与回复编排负责确定轮次，`ReplyDelivery`（`processing/reply_dispatch.py`，保存正式回复并交付行动）负责登记正式消息。回复编排保证轮次结束及正式材料完整性，记忆写入技能转换输入；Memory 不回查聊天数据库进行二次核验。调用时点如下：

| 时点 | 原始记录与轮次处理 | Memory 调用 |
| --- | --- | --- |
| 每条用户消息到达 | 保存聊天原文并加入待处理输入 | 不调用 `write`，不建立单句记忆 |
| 固定本次回复的输入批次 | 分配稳定轮次标识，持久化全部用户消息与轮次的关系 | 仍不写记忆 |
| 每句角色回复正式成立 | 保存原文及轮次关系；草稿不纳入 | 不逐句调用 `write` |
| 轮次正常完成或中断 | 冻结本轮全部正式材料，排除草稿，将结束状态、冻结材料与待写入登记原子提交 | 经记忆写入技能调用一次 `write(chat_round)`，用户侧全部输入合成一个条目，角色侧全部正式回复合成另一个条目；没有正式回复时只生成用户侧 |
| 写入失败或进程恢复 | 由回复编排读取持久化轮次状态、待写入登记与冻结材料 | 使用相同轮次标识重试，不追加重复条目，不重新生成角色回复 |

未形成轮次的用户输入仍保留为待处理消息，不提前成为记忆。已固定批次但尚未正式回复的取消场景，将该轮标记为中断并写入用户侧；进程退出时，恢复流程先根据持久状态将未结束轮次收尾，再登记写入。记忆失败记录并向上传播；待写入登记用于显式重试和恢复，不构成静默回退。

正常路径每轮只写一次；重试可以重复调用，但同一轮次只形成一组稳定条目。主动发言在本次发言完成或中断后以 `proactive` 写入，仅包含已正式保存的角色发言。当前“正式”仍以聊天记录成立为准，不改为客户端播放完成。当前未结束轮次的原文通过近期上下文参与回复，不依赖提前索引。索引模型调用不插入逐句语音交付路径，后续查询对所需未就绪索引明确失败。

**通话。** `LookupCallMemoryHandler`（`handlers/action/call_memory.py`，实时通话的记忆工具行动）及其他已启用的通话检索入口共用新读取接口，不改变现有检索触发方式，不强制新增每轮查询。保留上下文中的已召回记忆池，但使用前复核授权。`skills/cognitive_maintenance/_call.py` 移除事实提取与写入分支，继续画像、概要、压缩与进度提交；聊天回填、迁移、显式外部提取均识别并排除通话总结。已有通话事实仅以旧记忆迁移进入。

**动态。** `DynamicObservedHandler`（`handlers/stimulus/dynamic_observed.py`，接纳用户动态／评论并决定回复）不再先提取事实，按实际接纳的正文和评论同步来源。`PublishDynamicHandler` 与 `ReplyDynamicHandler`（分别位于 `handlers/action/dynamic.py`、`dynamic_reply.py`，提交发布效果）在正式发布成功后以返回的持久身份接入；数据库发布事务同步登记来源，索引失败不能将已经发布的事实报告为未发布，更不能重新发一份动态。正文命中只返回正文，评论命中补正文、直接父项及该项的天依直接回复；不递归、不补同级其他评论。共享正文在结果合并时只呈现一次。删除／撤权后权威读取拒绝已失效资料，索引清理不得决定可见性。

**歌曲。** 外部采集与解析仍在世界任务中完成；接纳流程校验来源和业务规则后，只调用一次 `Memory.write(access, memory_input)`，其中输入类型为 `song`，`materials` 仅包含一份 `SongMemoryMaterial`，携带稳定歌曲标识、歌名、别名、歌词、简介及已有署名。来源引用由歌曲标识派生，不传入版本号或重复正文。禁止事实接纳处理器或技能先写歌曲数据库、再调用 Memory 建索引；它们经统一记忆写入技能提交资料，不新增独立歌曲存取门面。接纳后需要触发的角色行动仍由技能／处理器编排。

Memory 内部封装现有结构化歌曲存储，不要求将歌曲表压成通用文本表。歌曲表是歌曲资料的权威正本，通用记忆记录保存其来源引用和检索投影，不再维护另一份可独立修改的歌曲资料。歌曲正文与待索引登记在歌曲存储自身的事务中提交；若歌曲库与通用记忆库是不同数据库，登记保存在歌曲库，不能声称跨库 SQL 原子提交。歌曲写入在同一歌曲标识下串行处理；首次持久化内容时记录来源输入摘要，后续投影按歌曲标识和内部输入摘要幂等构建。第一版同标识同内容用于重试，同标识不同内容明确报冲突，不提供无版本校验的任意资料覆盖；采集资料修订协议留待后续设计。只有全部就绪才返回写入成功；失败明确暴露，保留已提交资料与未就绪状态，显式重试同次写入可继续构建，不重复新增歌曲、不静默使用旧索引冒充写入成功。

歌名／别名和歌词按已有段落或固定长度窗口索引，内部保持字符偏移和原文；不是对普通聊天逐句拆分。命中歌词窗口后，公开结果默认返回所属歌词节点的整段正文，不暴露窗口标识或区间；多个命中先保留依据，再由 select 按内容节点合并。简介与已有署名可通过歌曲关联返回。调用方查询歌曲资料统一使用 `Memory.search`：提供规范歌曲身份时直接定位该歌曲的授权资料，不要求先语义召回；已知歌曲不存在或不可访问时按精确读取的错误契约失败，不猜测替代歌曲。既有歌曲知识候选查询使用同一接口的歌曲类型过滤与 `max_candidates`，不把有界召回声明为完整曲库枚举；`SingingSkill.catalog` 只枚举可唱目录，不代替知识目录。`search` 返回资料候选，回复准备阶段通过 `select` 合并并重排，不恢复独立的歌曲知识公共门面。

实际演唱仍查询 `SingingSkill` 的可唱状态、唱段和音频，资料中的歌手、歌词或歌曲存在性都不能证明可唱。第一版不建立歌曲知识 ID 到演唱资源身份的统一映射，缺少关联不是迁移阻断项。两套数据各自保留原有标识，歌曲资料仍可检索，实际播放只使用资源目录身份；数据来源统一留待后续。公共歌曲资料不得携带用户私有信息。


**漫步。** 当前 `world/citywalk/runtime_scheduler.py` 调用 `memory_ingestor.py` 的 `CitywalkMemoryIngestor` 直接写向量，必须停止这条旁路。任务继续保存正式活动报告，经 WorldObservation（世界观察事实）接纳后，由 `CitywalkObservationHandler`（`handlers/stimulus/citywalk.py`，接纳完成活动并生成动态）同步活动及原始见闻，再决定表达。使用报告／活动稳定身份，不以日期充当场次身份。既有 TRAVEL 事件可能只保存摘要，迁移不能虚构明细。

### 检索、关联与容量

1. 在任何模型调用前确定可见来源；向量和 BM25 两路都先限制授权范围，不先取全库前若干条再过滤。动态补全逐项重新授权。
2. 预处理调用 `search`，查询使用当前输入及有界近期文本，不调用生成模型生成记忆关键词。中文分词使用基准的同版方案并记录配置。两路按排名融合（RRF，即倒数排名融合），不直接相加不同尺度的原始分数。
3. `search` 将种子命中补全为聊天轮次或动态直接关联候选，内部保留歌词和漫步的命中依据，对外返回内容正文，并按 context 规则补概览，不去重重排。回复准备阶段将同批所有候选交给 `select`，按对象及内容引用合并重复，并在 Memory 内部按原始消息映射去重，再对实际准备送入回复的材料重排、分配预算，并保留已有截断标记。不能在各预处理输入上分别重排截断后再假装完成全局选择。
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
| 动态与评论 | 只迁移角色已接纳或正式发布、且有权访问的范围；按根正文建立线程对象，并按真实回复目标填写 reply_to_content_id，不能扫描全库后宣称全部被角色知晓 |
| 画像、上下文、进度 | 保留画像正文、归属及原存储位置，不新增画像版本或画像提交回执，保留既有维护批次与冻结提案；初始化上下文从 Memory 兼容接口读取；新索引版本独立维护，不能复用认知维护进度跳过数据 |

迁移按三层分别核对：

1. 以可靠轮次、歌曲、活动及动态根正文建立对象；同一归属范围内的同一业务标识只映射到一个对象，公共歌曲按歌曲标识统一定位。旧组标识仅作迁移映射键，不继续作为第二套公开标识。
2. 旧有效记忆正本尽可能沿用为内容节点标识；合并或拆分时记录逐条映射。歌曲建身份信息、简介、歌词节点；漫步总结与见闻分开，空总结不创建空节点；动态正文和评论分别建节点。
3. 有确切轮次证据的聊天形成双方节点；无轮次证据的原文放入独立 `text_record` 对象，保留 `original_text` 和实际说话者，不标成事实、完整轮次或角色承诺。无法核实作者时列入预检，不伪造作者。
4. 从原始记录恢复 object_id、source_id 及 reply_to_content_id 外键，核对唯一归属、来源接纳映射、线程一致性、目标存在性及无环约束。已有完整父链不能自动变为检索时返回全部祖先的规则。发现未知关系、`contains` 或不能安全映射的边，列为阻断项并保留报告，不静默丢弃或扩展范围。
5. 检索片段从内容节点重建，旧向量标识只用于核对迁移来源，不能成为关系端点。改变歌词切片参数不得改变歌曲对象、歌词内容节点或关系标识。
6. 验收分别记录对象数、内容节点数、片段数及非空回复引用数，不要求它们相等；所有有效旧记录必须可追溯到目标节点或明确处置结果。验证没有总结的漫步仍可精确定位，且完整对象请求只覆盖该对象，超限返回容量内原文与截断标记；原文范围由内部记录核对，不增加公开位置字段。

部署数据未在本轮读取，数量、归属完整度和历史轮次可恢复比例必须由预检报告给出，不以源码字段存在推断线上数据齐全。

#### 切换流程

1. **只读预检**：列出版本、数据库与索引位置、来源数量、孤立向量、旧配置、未知归属、缺失资料和未完成维护批次，生成确定的迁移计划。未知归属和非法关系是切换阻断项，不自动猜测或丢弃；人工修正来源清单后重跑。
2. **停止写入并备份**：停业务运行时，等待聊天和通话收尾及已提交事务完成，保留管理入口。若仍有旧维护未完成，不启用新代码处理旧冻结候选；先在旧版本显式收尾，无法完成则阻止切换。备份 SQL、旧索引、歌曲／漫步必要资料、配置和版本清单，并校验摘要。
3. **离线构建**：在隔离副本和新向量集合构建四表、外键／回复引用及两路索引；旧存储不覆盖。按固定来源身份、输入摘要和配置清单记录进度，重跑复用成功结果，失败明确退出。数据结构升级增加表／列，第一版不物理删除旧表。
4. **核对**：逐来源比对身份、正文摘要、归属及处理结果；每条有效旧记录必须有新记录或经确认的处置说明。运行 A15、A18—A21、A26—A33 和已知歌曲／漫步查询，检查用户／角色隔离及通话总结排除。
5. **切换**：迁移报告无阻断项后，在停写状态提交新 schema 与索引配置清单，启动仅支持新配置的代码；未完成迁移则启动失败。删除旧运行时读取兼容和直接向量写入路径，不通过双读长期维持旧系统。
6. **回退与清理**：不提供自动回退。只有尚未恢复写入时，运维可显式恢复整套备份和旧版本；恢复写入后不能简单还原旧库丢弃新数据，需另行制定数据补偿计划。备份按维护者保留策略处理，不由本功能自动删除。

#### 导入导出与配置

本次输出契约精简不要求修改记忆正文或重分配对象／内容标识。调用方将返回正文类型统一迁到 `MemoryContentView`，移除对来源字段及字符区间的读取或回传；不分配新的摘录标识。歌词来源字段、切片偏移及消息映射仍由内部存储和索引重建保留，不能因删除公开字段而丢失溯源信息。来源映射、内部索引配置摘要和模型配置摘要继续保留；公开候选不再携带它们，导入导出也不以候选响应结构作为数据归档格式。新归档不添加请求回显、公开版本令牌、可推导的完整性标记或冗余内容引用列表。

返回类型迁移将直接命中与关联项统一展平，保留每项对象、内容类型、正文与自身截短状态；不保留嵌套召回树、来源权重或按命中起点级联剔除规则。召回路径与候选池统计改由内部诊断日志供评测读取，长期记忆对象及内容外键不受此返回结构调整影响。

调用方迁移同时覆盖预处理、回复准备和通话记忆池：查询信息由发起请求的编排层持有，池中的有效材料保留 `content_ref`，交给 select 复核权限。旧运行时的候选缓存不作为迁移正本，不编造版本字段来适配新接口；停写切换后由新接口重新召回，长期记录按数据迁移方案保留。验收同时覆盖撤权／删除与新增成员，不能继续把成员增加判为整批候选过期。

可见性迁移将旧 `private` 一律转换为 `user_character_private`，不默认跨角色共享；其他范围保持原意。显式新建的 `user_private` 导入导出必须保留该范围和所属用户，不能重新附加所属角色过滤，也不能扩展到其他用户。迁移适配器与查询过滤同时更新，不能只改枚举文字。

当前 `infrastructure/data_transfer/_schema.py` 的 `VERSION=1`。新增归档版本 2，携带业务对象、内容节点、有序原始材料、来源映射、对象／来源归属外键和回复自引用，不导出可重建向量或检索片段身份。新版读取器明确支持版本 1 到规范来源的单向转换；这是文件格式兼容，不是旧运行时记忆检索兼容。版本 2 遇不支持的旧服务端明确报错，不降级丢关系。跨用户恢复沿用现有身份重映射，按对象、内容和来源的独立映射重写所有外键、自引用及业务来源身份，不复制旧权限；不得遗漏来源、对象或回复目标的身份重映射或把片段标识恢复为节点标识。

保留 `application/user/data_transfer/service.py` 的预览、停用相关交互、备份、事务回执语义，以及 `transfer_projections.py` 的显式投影补偿职责；新索引重建纳入同一流程，不能 SQL 成功却把缺索引的恢复报告为完成。仅展示的外部历史继续排除，显式提取入口见 A21。

配置新增 Memory 模型／索引版本、两路候选池参数、`max_candidates_limit`、`max_returned_nodes`、`max_returned_tokens` 及独立演唱决策模型；演唱决策配置指定百炼 `decision-model`、业务空间对应端点及凭据引用，区别于普通聊天模型配置。Memory 配置和迁移同时纳入别名维护数据及其派生索引。保留歌曲情感标签及学歌标注配置；移除聊天时独立的目标情感推断调用及旧 sing_attempts/random_song 自动选歌编排，改由 Reply 理解条件并选择具体资源。专用决策模型仅输出演唱请求判断。移除草案中的每页容量配置和游标状态设计；调用方迁到 `max_candidates` 与截断标记。画像模型配置保持，画像迁移不补版本或操作标识；内部索引配置摘要仍独立保留。普通 `topic_extractor`、显式记忆短语和普通提取模型配置在迁移工具中给出旧键处置，运行时遇未迁移旧键报错；显式外部导入提取模型迁到其专用配置，不被误删。未配置模型或索引未就绪不静默禁用检索。若保留既有显式“关闭长期检索”配置，查询明确返回 disabled 状态、正式来源仍保存，重新开启需完成索引构建，不返回含糊的空命中。

## 备注

### 关键技术选型

- 保留独立 Memory 模块，统一写入与读取；采用 SQL 规范正本、可重建索引和少量确定关系。第一版不引入独立记忆进程或图数据库。
- QwenRAG 是检索算法参考，采用向量检索与 BM25（基于词语匹配的相关性排序）双路召回和排名融合；`search` 生成候选，`select` 去重、重排并控制最终预算。不整体复制基准内存存储、评测网关和按考试截止点回滚的实现。基准代码的位置与作用见 PRD 第 3.1 节。
- 在 QwenRAG 基础上增加 Memory 内部别名库。准确歌名和已知别名优先进行明确匹配；歌词引用使用 BM25，记错歌词、近义表达和情感条件由向量召回补充。中文分词效果用实际歌名、创作者称谓和歌词验证，不以成功接入 BM25 代替质量验收。别名处理规则见下节。
- 演唱决策选用阿里云百炼正式版 `decision-model`，通过专用 `/compatible-mode/v1/systemone` 接口提交业务状态 `state` 和 `choice` 问题，从“请求演唱／未请求演唱”两个选项中选择，并转换为 wants_singing 布尔值。它不是普通聊天补全接口；供应商适配放在 `infrastructure` 模型访问层，演唱决策技能负责构造问题和解析结果。官方提供选择、是否判断及评分能力，本版请求识别只需要 `choice`。接口依据为[百炼决策模型 API](https://help.aliyun.com/zh/model-studio/decision-model-api)及[正式版模型说明](https://docs.bailian.console.aliyun.com/zh/model-studio/decision-model-stable)，选型核对日期为 2026-12-02。
- 第一版先使用决策模型零样本调用，不实施微调或本地部署。专用模型仅识别用户演唱请求；具体歌曲、情感及唱段选择归 Reply，实际能力与音频执行归演唱技能。接入前验证目标业务空间、地域和凭据可用性，记录真实延迟、费用及识别准确性；官方支持不等于当前账号已完成接入。概率和置信度仅用于诊断，不引入自动回退策略。
- 图片／音频消息使用现有预处理确认的文本描述及原消息身份，不把二进制文件直接当文本索引；普通语音消息不等于实时通话。
- 角色画像更新仍需要模型，由 Memory 公开兼容接口封装；认知维护决定触发、冻结与提交进度，不自行持有另一套画像算法。已记录的事实与可重建投影分开，错误在产生位置记录后传播。

### 别名库与查询扩展

第一版由管理员维护一份全局公共圈内术语别名库，对所有用户生效。它是 Memory 内部的查询辅助数据，不新增公共接口或记忆层级。拟用部署配置文件保存记录，每条记录包含 `alias: str`（非空称谓）、`canonical_name: str`（非空规范名称）及 `description: str`（含义解释）；采用去除首尾空白后的精确称谓匹配，同一称谓不得对应多个记录，冲突配置启动时明确报错。只收录管理员确认可直接解析的称谓，如“教主 → ilem”；有歧义的称谓不加入确定性扩展。

查询保留原文并补充命中称谓的规范名称，交给现有双路检索和融合；解释文字可作为术语理解资料交给 Reply。不把上传者自动等同于词曲作者，没有可靠署名资料时不宣称找到了该作者的作品。未收录或含糊称谓保留原文，由 Reply 根据上下文理解或澄清。歌曲材料已有 aliases 继续作为歌曲自身的检索资料，不等同于圈内术语库，也不用于建立知识库与音频资源的统一身份映射。

普通聊天和 Memory.write 不修改该库，不支持用户私有别名、来源权限继承或自动学习。管理员修改配置后重启加载，加载失败明确报错；库随部署备份和恢复，不随个人聊天数据导入导出。用户归档恢复不覆盖管理员配置。冻结评测记录别名配置快照，对照原始 QwenRAG 与增加别名解析后的结果。

查询扩展不调用生成模型重写关键词，不改变 association 模式或候选容量，不自动执行通用多跳。内部日志记录命中别名和扩展词，不增加公开来源字段。知识记录仍遵守原有访问权限；公共别名不能使私有内容变成可见内容。

### 非目标

不实现新通话全文持久化或通话总结索引；不实现 dreaming、通用冲突裁决、主动提及账本及降权、专门表达策略引擎、日期到期候选、自动人物／项目聚合、通用多跳、全领域知识采集或专用注意力模型训练。不变更客户端界面和协议中的聊天呈现，不把正式记录等同于播放完成。

### 未来目标

后续统一歌曲知识与演唱资源的数据来源，学歌完成后按角色登记对应歌曲的可唱能力及资源关联；第一版不实现该关联。后续持久化完整通话文本，按用户与天依双方分别分块、轮次关联；再依据评测失败案例引入时间候选、表达策略、定时整理和自动关联。新增能力应在 Memory 内部扩展实现，除非调用方确实需要新的业务语义，不让 skills 学习索引细节。

### 开发拆分与审查事项

按可验证的交付结果拆为以下工单。每个工单包含范围、前置依赖、关闭条件和对应 A 条款原文，不按文件或测试类型拆分；原则上一个工单形成一个可独立审查的交付。跨工单验收项在工单正文中明确分工，不能因其中一部分完成就宣称整条通过。

| 工单 | 可闭环交付 | 前置依赖 | 验证重点 |
| --- | --- | --- | --- |
| [#482](https://github.com/SheepLiu712/Agent-LuoTianyi/issues/482) 冻结基线与门槛 | 旧实现、原 QwenRAG 的可复现结果及负责人确认的门槛 | 无 | A22 基线；真实数据、模型、成本与延迟，以及部署输入容量 |
| [#483](https://github.com/SheepLiu712/Agent-LuoTianyi/issues/483) 轮次记忆与混合检索 | 公开 write→search→重启读取的持久化闭环 | 无 | 输入结构校验、聊天双方分块、主动发言、权限、幂等、索引故障、双路召回及容量；不校验原始业务状态 |
| [#484](https://github.com/SheepLiu712/Agent-LuoTianyi/issues/484) 聊天召回与重排 | 实际聊天预处理召回、回复 select、正式轮次写入 | #483 | A01—A04、A06、A23；调用方保证结束状态、完整正式材料及冻结重试，另验聊天截断、权限复核与去重 |
| [#485](https://github.com/SheepLiu712/Agent-LuoTianyi/issues/485) 画像与通话只读 | 画像维护兼容，通话能回忆但不新增记忆条目 | #484 | A12、A17、A24；画像替换、冻结重试和通话写入禁区 |
| [#486](https://github.com/SheepLiu712/Agent-LuoTianyi/issues/486) 歌曲知识与术语库 | 歌曲统一写入及歌词召回、管理员公共别名解析 | #484 | A07、A25、A34；歌曲分层、冲突、全文返回及知识/资源分离 |
| [#487](https://github.com/SheepLiu712/Agent-LuoTianyi/issues/487) 漫步关联 | 日期查找与完整活动读取闭环 | #484 | A08、A29；无总结、同日不同活动、完整读取容量截断 |
| [#488](https://github.com/SheepLiu712/Agent-LuoTianyi/issues/488) 动态关联 | 正文/评论写入、直接关系扩展与实时权限 | #484 | A13—A15、A27；深层回复、非法关系、撤权及新增成员 |
| [#489](https://github.com/SheepLiu712/Agent-LuoTianyi/issues/489) 演唱请求识别 | 独立技能的真实百炼调用 | 无 | A36；请求/能力询问/讨论/否定及失败语义 |
| [#490](https://github.com/SheepLiu712/Agent-LuoTianyi/issues/490) Reply 选歌与执行 | Reply 选择资源、校验、回复及实际演唱/学歌 | #484、#489 | A10、A11、A35、A38、A39；与 #486 联合完成 A37 |
| [#491](https://github.com/SheepLiu712/Agent-LuoTianyi/issues/491) 历史迁移及归档恢复 | 副本预检、重跑、导出、跨实例导入、重新查询 | #485—#488 | A18—A21、A30、A34；无轮次历史、旧通话、关系与配置隔离 |
| [#492](https://github.com/SheepLiu712/Agent-LuoTianyi/issues/492) 整体验收与切换 | 最终对照、显式切换、旧路径清理和文档归档 | #482、#485—#488、#490、#491 | A01—A39 的证据覆盖，A22 最终门槛及真实聊天 |

优先开展 #482、#483、#489；它们分别缩短质量基线、记忆技术和模型接入的不确定性。#484 完成后，各来源和演唱交付可独立推进。#491 的预检样本整理可提前进行，最终迁移恢复验收需等待各来源语义落地。实现可在功能分支分批合入及验证，不在迁移和总体验收完成前切换生产；不增加旧检索自动回退。

每个工单关闭时附实现 PR、可复现命令、关键输入输出和未验证范围。模型识别及检索质量必须提供真实运行证据；接口、权限与故障行为可用确定性测试。#492 复用已有证据并补跨模块验证，不把全部测试重写一遍。#482 门槛未确认时不能关闭 #492。

本轮独立子代理已复审接口可实施性，已处理原 5 项及随后 2 项契约缺口；这不代表运行验收或线上验证完成。质量门槛和部署输入容量仍按上述工单验证。工单创建时本确认稿仍有未提交修改，开始实现前应将确认稿纳入版本控制，避免仅凭旧远程文档实施。`docs/代码地图.md` 与 `CONTEXT.md` 的旧职责描述随对应实现更新，最终交付随 PR 归档本 SPEC。
