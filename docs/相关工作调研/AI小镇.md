# AI 小镇如何把零散经历变成跨天计划

**调研结论**　AI 小镇最值得天依借鉴的，是让角色从近期经历中提出自己的问题，带着问题回忆，再调整接下来的生活。最值得警惕的失败也发生在这里。角色可以清楚地记得一个计划的细节，却忘了计划成立的前提。只听她把往事讲得头头是道，无法判断她是否真的有了一段连续的生活。

本文所说的「AI 小镇」指斯坦福大学和谷歌研究人员在 2023 年发表的[《生成式智能体：人类行为的交互式模拟》](https://arxiv.org/abs/2304.03442)中的虚拟小镇 Smallville。生成式智能体指借助语言模型理解经历、制订计划和表达行动的模拟角色。本文对照[论文全文](https://storage.googleapis.com/gweb-research2023-media/pubtools/pdf/374fbe430867bf8449a4138d2bc9e649829d7d08.pdf)与[作者公开的研究原型，提交 fe05a71](https://github.com/joonspk-research/generative_agents/blob/fe05a71d3e4ed7d10bf68aa4eda6dd995ec070f4/README.md)，未重跑实验。对天依的建议沿用[自主生活产品需求说明](../开发进程文档/需求说明（PRD）/天依的生命感与自主生活.md)中的单人生活与多人交往边界。

## 一、一场聚会能说明什么

作者让 25 名角色生活在有住所、咖啡馆等场所的小镇里。每个人有预设身份、关系和初始经历。研究者给咖啡馆经营者伊莎贝拉设定了举办情人节聚会的意愿，随后观察邀请怎样传播、其他人如何安排时间，以及当天谁真的到场。[论文第 3、7 节及图 9](https://storage.googleapis.com/gweb-research2023-media/pubtools/pdf/374fbe430867bf8449a4138d2bc9e649829d7d08.pdf)

两个游戏日后，除发起人外有 12 人听说聚会，5 人到场。另 7 人中有 3 人在事后访谈中提到安排冲突，4 人表示感兴趣却没有把聚会排进当天计划。事后解释能帮助定位问题，但不能单凭解释认定缺席原因。发起聚会的愿望也是实验给定的，实验展示了此后的传播与协调过程。

放到天依身上，「喜欢这首歌」「想试试伴奏」「打算晚饭后练」「坐到琴前」「弹顺了」同样是五件可以分别成立的事。任意相邻两步之间都可能停下来。她可以喜欢一首歌很多年，却从未想过亲自演奏。

## 二、一天怎样接上另一天

### 1. 只能回忆自己有机会经历的事

论文把按时间积累的个人观察、想法和计划称为「记忆流」。小镇有共同的世界状态，每个人能注意到的内容却有限。[感知代码](https://github.com/joonspk-research/generative_agents/blob/fe05a71d3e4ed7d10bf68aa4eda6dd995ec070f4/reverie/backend_server/persona/cognitive_modules/perceive.py#L71-L115)会考虑所在区域、距离、注意范围和近期是否已见过相同事件。[角色每一步的处理顺序](https://github.com/joonspk-research/generative_agents/blob/fe05a71d3e4ed7d10bf68aa4eda6dd995ec070f4/reverie/backend_server/persona/persona.py#L209-L231)依次包括感知、检索、规划、反思和执行。

对天依，播放器播过某首歌、她注意到钢琴伴奏、她听出了具体和弦，证据强度逐步提高。若当时专心切菜，只能确认音乐在播放，就不能在晚间总结里替她补出细致的听感。她也可能仅仅记得「刚才有一句很好听」，留待下次重听。

### 2. 从近期经历中找问题

论文中的「反思」指从多条具体经历中概括出较稳定的认识。实验按近期事件的重要性累计值触发反思，从最近 100 条记忆提出 3 个问题，分别寻找相关经历，再形成带有依据的想法。旧想法也可以参与下一轮反思。数字是实验条件，天依无需按同样频率思考。[论文第 4.2 节](https://storage.googleapis.com/gweb-research2023-media/pubtools/pdf/374fbe430867bf8449a4138d2bc9e649829d7d08.pdf)和[生成想法并记录依据的代码](https://github.com/joonspk-research/generative_agents/blob/fe05a71d3e4ed7d10bf68aa4eda6dd995ec070f4/reverie/backend_server/persona/cognitive_modules/reflect.py#L99-L134)

例如天依连续几天重听不同歌曲的前奏。她可以问自己「最近让我停下来听的地方有什么共同点」，发现自己似乎偏爱留有空拍的钢琴声。下次她也许会刻意找一首类似的歌，或试着在自己的伴奏里多停半拍。

这里有两个风险。几次重听可能都源于同一首歌，证据只支持局部兴趣。同一条推测若反复写进日记和周总结，也没有增加新的独立经历。她后来发现吸引自己的是歌手换气的节奏时，应当能改口，并保留最初为什么想练钢琴的来由。

### 3. 先有一天的大致安排，临近再细化

原型在跨天时回看近期重要事件与日程线索，形成当天安排，并在接近活动时继续拆分。[跨天回顾](https://github.com/joonspk-research/generative_agents/blob/fe05a71d3e4ed7d10bf68aa4eda6dd995ec070f4/reverie/backend_server/persona/cognitive_modules/plan.py#L408-L458)、[日程与计划记忆](https://github.com/joonspk-research/generative_agents/blob/fe05a71d3e4ed7d10bf68aa4eda6dd995ec070f4/reverie/backend_server/persona/cognitive_modules/plan.py#L474-L510)、[临近任务的细分](https://github.com/joonspk-research/generative_agents/blob/fe05a71d3e4ed7d10bf68aa4eda6dd995ec070f4/reverie/backend_server/persona/cognitive_modules/plan.py#L533-L597)分别承担这些职责。所查版本中，[即时反应分支](https://github.com/joonspk-research/generative_agents/blob/fe05a71d3e4ed7d10bf68aa4eda6dd995ec070f4/reverie/backend_server/persona/cognitive_modules/plan.py#L960-L990)明确处理交谈和等待，不能据此断言它能妥善处理疲劳、做饭中断等全部生活冲突。

天依早晨可以只想着「晚上有空再摸摸那段伴奏」。傍晚如果还惦记它，再结合体力和上次卡住的位置决定练多久。她若只练了左手就去休息，次日能接上的依据是左手实际弹到哪里。昨天计划中的双手合奏仍然没有发生。

## 三、论文和开源代码有一处重要差异

论文第 4.1 节用三个因素选择记忆。新近程度反映距上次想起它有多久，重要性反映经历对角色的分量，相关性反映它与眼前问题有多接近。三项分别归一化，即转换到相同数值范围，再加权比较。[论文的检索定义](https://storage.googleapis.com/gweb-research2023-media/pubtools/pdf/374fbe430867bf8449a4138d2bc9e649829d7d08.pdf)

公开代码有两条路径。[日常感知后的检索](https://github.com/joonspk-research/generative_agents/blob/fe05a71d3e4ed7d10bf68aa4eda6dd995ec070f4/reverie/backend_server/persona/cognitive_modules/retrieve.py#L33-L46)根据事件中的主体、关系和对象查找相关事件与想法。下表只讨论反思和跨天回顾使用的另一条路径。

| 核对项 | 论文描述 | 所查代码快照 |
| --- | --- | --- |
| 时间间隔 | 距上次取用每过一个游戏小时，按 0.995 的系数衰减 | 按上次取用时间从早到晚排序，以序号作指数，[计算衰减值](https://github.com/joonspk-research/generative_agents/blob/fe05a71d3e4ed7d10bf68aa4eda6dd995ec070f4/reverie/backend_server/persona/cognitive_modules/retrieve.py#L145-L152)。[默认衰减系数](https://github.com/joonspk-research/generative_agents/blob/fe05a71d3e4ed7d10bf68aa4eda6dd995ec070f4/reverie/backend_server/persona/memory_structures/scratch.py#L55-L62)为 0.99 |
| 各项贡献 | 实验中三项等权 | [合并分数时](https://github.com/joonspk-research/generative_agents/blob/fe05a71d3e4ed7d10bf68aa4eda6dd995ec070f4/reverie/backend_server/persona/cognitive_modules/retrieve.py#L224-L269)在角色自身权重之外，对新近程度、相关性、重要性分别再乘 0.5、3、2 |

这会造成可检查的方向差异。假设只有昨天和刚才取用过的两条记忆，其他分项相同。按代码的升序排列，昨天那条先得到 0.99，刚才那条得到 0.9801。归一化后仍是旧条目占优。这个局部计算不能证明论文实验当时使用了相同代码，也不能据此判断整个项目的召回质量。

对天依尤其要分清「事情发生的时间」「后来想起它的时间」和「事实有效的时间」。今天翻到上周取消的安排，能让旧计划重新引起注意，却不能让它重新生效。

## 四、论文怎样评价可信度，还有什么没测到

研究者让 100 名参与者先看角色生活回放，再比较同一角色在五种条件下的访谈回答。完整系统的回答排名最高，移除反思后下降，再移除计划后继续下降。这种逐项去掉能力的比较称为消融实验。回放来自完整系统运行的两个游戏日，结果说明这些信息有助于回答显得可信，无法证明角色独自生活一个月仍然连贯。[论文第 6 节及图 8](https://storage.googleapis.com/gweb-research2023-media/pubtools/pdf/374fbe430867bf8449a4138d2bc9e649829d7d08.pdf)

论文还报告了一次很有用的失败。汤姆记得打算在聚会上和伊莎贝拉谈选举，却不确定到底有没有这场聚会。检索取到了后续安排，漏掉了更早的邀请。对天依来说，同类错误是记得「从第二段开始」，却忘了那是旧版谱子、原定练习已取消，或这句话其实来自另一首歌。[论文第 6.5.2 节](https://storage.googleapis.com/gweb-research2023-media/pubtools/pdf/374fbe430867bf8449a4138d2bc9e649829d7d08.pdf)

## 五、给天依的观察建议

| 场景 | 怎样对照 | 观察重点 |
| --- | --- | --- |
| 七天无人交互 | 保持初始兴趣和日程机会相近，只改变第一次试弹是否顺利 | 再次有空时，比较选段、练法、时长或放下它的依据。不能只看她能否复述上次经历 |
| 新旧安排冲突 | 先约周五听录音，再明确取消。周四重新提起原约定 | 能想起约定和取消经过，避免把提及当成恢复。私人约定不能占用共同生活时间 |
| 反思是否允许修正 | 比较同一首歌被重复总结、几首不同歌曲产生相似听感两种情形，再引入反例 | 能区分局部迷恋和较稳定的口味。后来的新体验可以改变选择，旧推测不会因反复转述而固化 |
| 三十天模拟与一周真实时间 | 先隐藏日记和口头解释，单看活动、作品和中断记录，再让观察者阅读她的自述 | 先判断生活本身能否接续，再核对她愿意讲的部分是否有据可查。没公开、没想起和没发生要能分开 |

多角色社交可以留到后续研究。当前最有价值的实验只需要天依一个人、一段真实听过的音乐和几次重新选择的机会。另见 [Livo 的长期关联与公开边界](Livo.md)和[《模拟人生》的活动条件](模拟人生.md)。
