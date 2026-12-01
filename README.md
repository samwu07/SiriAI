# SiriAI —— 让本机 Siri 接入你自己的模型

一个 rootless 越狱插件（Theos/ElleKit 风格，dylib 注入 `assistantd` 与 Siri 相关进程）。
它**不替换 Siri**：闹钟、计时器、电话、App 操作仍由原生 Siri 处理；只有当 Siri 自己答不上来、
悄悄退化成"网页搜索"时，把这个问题转给你配置的 OpenAI 兼容模型，并把模型回答写回 Siri 的
回答卡片，用 Siri 原本的声音念出来。

```
用户 → Siri 识别 → 原生处理成功 → 原样显示/朗读（不经过模型）
                  ↘ 退化为网页搜索 → 拦截卡片 → 调用模型 → 改写卡片文本 → Siri 朗读
```

## 兼容性

| 项目 | 值 |
| --- | --- |
| 本机 | iPad7,5 / iPadOS 16.3.1 (20D67) / arm64 |
| 越狱 | rootless（`/var/jb`，ElleKit 注入） |
| 注入进程 | `assistantd`、`assistant_service`、`SiriViewService`、SpringBoard |
| 目标接口 | 任意 OpenAI 兼容 `POST {baseURL}/chat/completions` |

hook 点在运行时用 `objc_getClass`/`class_getInstanceMethod` 探测，方法不存在就跳过并写日志，
不会因为系统版本不同而把 Siri 搞崩。

## 安装
最新版本直接下载：**[Releases](https://github.com/samwu07/SiriAI/releases/latest)**（`SiriAI_<版本>_iphoneos-arm64.deb`）。


本机是 rootless 越狱，`/var/jb` 属于 root，**不需要密码的安装方式**是把 deb 交给安装器：

1. 用 Filza 打开 `SiriAI_1.0.0_iphoneos-arm64.deb`，点“安装”（或 Sileo → 打开本地 deb）；
2. 安装器会以 root 写入 `/var/jb/usr/lib/TweakInject/` 并执行 `postinst`（首次写入默认配置、重启 `assistantd`）。

有 root 密码时也可以：

```sh
sudo dpkg -i SiriAI_1.0.0_iphoneos-arm64.deb
```

从源码构建（需要 clang + iPhoneOS SDK + ldid，本机工具链已准备好）：

```sh
CC=/var/jb/tmp/clang \
SDK=/private/var/mobile/Documents/Work/toolchain/sdks/iPhoneOS16.5.sdk \
LDID=/var/jb/usr/bin/ldid ./build.sh
./package.sh
```

`bootstrap-root.sh` 是给“有 root 的干净设备”用的一键脚本（装工具链 + SDK + 编译 + 安装）。

## 配置

配置在 `/var/mobile/Library/Preferences/com.siriai.plist`，用 `saircfg` 改：

```sh
saircfg set baseURL https://api.deepseek.com
saircfg set apiKey  sk-xxxxxxxx
saircfg set model   deepseek-chat
saircfg test "用一句话介绍你自己"     # 先验证接口通不通
saircfg set enabled 1
killall -9 assistantd                 # 重开 Siri
```

| 键 | 默认 | 说明 |
| --- | --- | --- |
| `enabled` | 安装即 `true` | 总开关；没有 API key 时不会改变 Siri 行为 |
| `baseURL` | `https://api.openai.com/v1` | 兼容接口根地址，不要带 `/chat/completions` |
| `apiKey` | 空 | `Authorization: Bearer <key>`；本地服务可留空 |
| `model` | `gpt-4o-mini` | 模型名；用 DeepSeek 的联网工具时必须是 `deepseek-flash` |
| `fallbackModel` | 空 | 主模型失败时的备用模型（限流时有用） |
| `systemPrompt` | 内置中文口语提示 | 自定义人设/语言风格 |
| `timeout` | `20` | 秒；单次 HTTP 请求上限 |
| `displayWait` | `12` | 秒；卡片展示前最多等模型多久（联网搜索通常 5–10s），超时保留 Siri 原结果 |
| `maxTokens` | `900` | 回答长度上限（`max_tokens`） |
| `cardMode` | `auto` | 卡片策略：`auto` 只保留与问题相关的卡片、其余摘掉；`hide` 全摘；`keep` 全留 |
| `historyTurns` | `6` | 多轮上下文保留几轮问答，`0` 关闭 |
| `historyIdleMinutes` | `10` | 空闲多久后自动忘掉上下文 |
| `webSearch` | DeepSeek 地址下 `true` | 声明 `deepseek_web_search`，由 DeepSeek 服务端联网搜索 |
| `readLinks` | DeepSeek 地址下 `true` | 声明 `deepseek_read_url`，让模型读用户说的链接 |
| `interceptWiki` | `true` | 是否接管 `KG#` 百科摘要 |
| `interceptCanned` | `true` | 是否接管「你好」「你是谁」这类内置寒暄 |
| `interceptAllQuestions` | `true` | 凡是「问句」都由模型回答（含日期/天气等 Siri 自有意图），设备操作类指令仍交给 Siri |
| `stripMarkdown` | `true` | 去掉模型输出里的星号/井号/反引号/链接等 Markdown，避免 Siri 念出「星号星号」 |
| `speakErrors` | `false` | 出错时让 Siri 念出原因，而不是保留原结果 |
| `debug` | `true` | 写日志（`/var/mobile/Library/Logs`，被沙盒挡时写进程容器 `tmp`） |

> 联网搜索与读链接是 DeepSeek 的服务端工具：搜索/抓取本身不计费，只算 token；
> 是否搜索由模型判断。`baseURL` 不是 `deepseek.com` 时这两个开关自动关闭，避免报 400。


## 多轮对话与联网

- **多轮**：插件在 Siri 进程内保留最近 `historyTurns` 轮问答（默认 6 轮），每次请求把它们按
  `messages` 一起发给模型，所以「那明天呢」「他后来怎样」这类省略问法能接上；空闲
  `historyIdleMinutes` 分钟后自动清空。`saircfg chat "问题1" "问题2"` 可在终端验证上下文。
- **联网**：`baseURL` 指向 DeepSeek 时自动在请求里声明服务端工具
  `deepseek_web_search` / `deepseek_read_url`，由 DeepSeek 决定是否搜索并带引用作答，
  搜索与抓取不计费（只算 token）。`saircfg set webSearch 0` 可关闭。
- **已验证**（本机真机，2026-12-01）：
  - `saircfg test "上海今天天气怎么样"` → 3.3s，返回当日台风/高温实况（说明服务端搜索生效，
    日志 `tools=on`）
  - `saircfg chat "上海今天天气" "那明天呢"` → 第二轮正确理解为「明天上海的天气」，4.5s

## 联网到底什么时候发生

三层决定，从外到内：

```
① 插件是否声明工具（webSearchMode）
   off    → 不给联网能力，纯本地知识
   auto   → 只在问题含「今天/最新/新闻/价格/天气/谁是…」时声明
   always → 一直声明（默认）

② 模型是否真的搜（DeepSeek 服务端判断，不可强制）
   声明工具只是「允许搜」；模型觉得不需要就不搜，此时与不联网几乎同价

③ 搜索结果进上下文（这才花钱）
   搜了才会把网页片段拼进 prompt，按输入 token 计费
```

实测（同一问题、同一个 key，`deepseek-flash`，thinking=off）：

| 问题 | 模式 | 输入 tokens | 模型实际搜了吗 |
| --- | --- | --- | --- |
| 霸王龙是什么 | always（声明） | 103 | 否 |
| 霸王龙是什么 | auto（不声明） | 103 | — |
| 今天有什么新闻 | always（声明） | 4,120 | 是 |
| 今天有什么新闻 | auto（声明） | 5,439 | 是 |

结论：**声明工具本身几乎不花钱**（103 vs 103），钱花在「模型决定搜索后返回的那几千字网页片段」上。
所以默认用 `always`：该搜的时候能搜，不该搜的时候模型自己省着。

## 成本控制

DeepSeek 计费要点（`deepseek-flash`，元/百万 tokens，2026-12 刊例）：

| 项目 | 空闲时段 | 高峰时段 |
| --- | --- | --- |
| 输入（缓存未命中） | 1 | 2 |
| 输入（缓存命中） | 0.02 | 0.04 |
| 输出 | 4 | 8 |

高峰 = 北京时间周一至周五 9:00–12:00、14:00–18:00；其余时间（含周末）按空闲价。
服务端联网搜索本身自 2026-11-18 起不再单独计费，但**搜索结果会拼进上下文按输入 token 计费**。

三个花钱的大头，以及默认值：

| 大头 | 默认 | 说明 |
| --- | --- | --- |
| 思考模式 | **关**（`thinking=off`） | DeepSeek 默认开启且 effort=high，思维链按输出价计费；Siri 场景不需要 |
| 联网搜索 | **auto**（`webSearchMode=auto`） | 只有「今天/最新/新闻/价格/天气/谁是…」这类问题才声明搜索工具 |
| 上下文 | `historyTurns=3`、`maxTokens=500` | 多轮历史每轮都会重复计费，别设太大 |

实测（同一台设备、同一个 key）：

```
霸王龙是什么       输入 103   + 输出 50    tools=off   ¥0.0003
今天有什么新闻     输入 5,439 + 输出 73    tools=on    ¥0.0061
```

即「联网问题比普通问题贵约 20 倍」，主要来自检索结果进入上下文，而不是搜索动作本身。

随时查看当天消耗：

```sh
saircfg usage
# requests   : 2 (networked 1)
# input      : 5542 tokens (cache hit 0)
# output     : 123 tokens
# est. cost  : ¥0.0061
```

极限省钱组合（不要联网）：

```sh
saircfg set webSearchMode off
saircfg set historyTurns 0
saircfg set maxTokens 300
```

## 排错

```sh
tail -f /var/mobile/Library/Logs/SiriAI.log
```

日志里会看到：注入到了哪个进程、hook 了哪些方法、捕获到的问题、模型耗时、卡片改写结果。
如果日志里没有 `hooked -[AFConversation ...]`，说明该进程里没有这个类（正常，只有 Siri 进程有）；
如果一直 `no question captured`，把日志发我，按实际类名补 hook。

## 卸载

```sh
sudo rm -f /var/jb/usr/lib/TweakInject/SiriAI.{dylib,plist} /var/jb/usr/bin/saircfg
killall -9 assistantd
```

## 原理与边界

- 只在 Siri **已经决定走网页搜索**时接管，因此不影响任何原生能力，也不需要伪造 Apple 服务端。
- 识别文本来自 Siri 自己的识别结果，不额外录音、不上传音频，只把文本发给你的模型。
- API Key 明文存放在 mobile 可读的 plist 中（Siri 进程以 mobile 运行，无法避免）；
  如在意，可改用仅监听本机的代理，把 key 放在代理侧，`baseURL` 指向 `http://127.0.0.1:PORT/v1`。
- 参考实现：[tr3tol/SiriAI](https://github.com/tr3tol/SiriAI)（iOS 18，GPL-3.0）的拦截思路；
  本插件针对 iOS 16 重写了 hook 与容错，未复用其代码。

## 已验证 / 待验证

- ✅ 本机编译通过（Procursus clang 16 + iPhoneOS16.5.sdk + ld64 951.9 + ldid）
- ✅ 注入加载通过：dylib 在真实进程里 `dlopen` 后构造函数正常执行，缺类时安全退出
- ✅ 端到端通过：假 `AFConversation` + 本地 HTTP 模型服务 → hook → 抓问题 → 请求 → 解析 → 改写卡片文本
  （`tests/smoketest.m`，`[test] result: PASS`）
- ⏳ 待真机验证：iPadOS 16.3.1 的 `assistantd` / `SiriViewService` 里网页兜底卡片的
  `dialogIdentifier` 是否仍为 `WEBINDEX#`，以及卡片是否经由 `AFConversation` 加入。
  首次运行后看 `/var/mobile/Library/Logs/SiriAI.log` 即可确认，若不一致按日志里的
  实际类名/标识补 hook。
