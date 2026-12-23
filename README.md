# weasel-input-stats

> 轻量、离线、隐私安全的小狼毫（Weasel / Rime）输入统计与速率分析插件 —— 支持**候选框随时查看**与**本地可视化图表看板**。

## 功能特性

- **隐私优先**：仅记录汇总后的数值指标（字数、上屏次数、有效时长、速率、时段分布），**绝不保存任何输入明文**。
- **候选框快捷查看**：中文输入状态下输入 `/tj`、`/tjr`、`/tjz`、`/tjy`、`/tjs`、`/tjall`，直接在候选栏查看统计结果；选中上屏会自动排除自身文本，不会重复计入。
- **离线可视化看板**：双击打开本地 `stats/dashboard.html` 即可查看交互图表，无需任何后端服务或联网：
  - 今日 / 本周 / 本月 / 历史累计核心指标卡（含昨日环比与连续打卡天数）
  - 近 7 天 / 近 30 天 / 近 12 周 / 近 12 月字数与平均/峰值速率趋势图
  - 24 小时活跃时段分布图（可按今日 / 本周 / 本月 / 全部切换）
  - 字符构成（汉字 / 英数 / 标点）环形图、平均码长与击键速率
  - 近一年 GitHub 风格输入热力图 & 每日明细表
  - 支持亮/暗色主题切换、演示预览、一键导出 CSV / JSON
- **科学速率口径**：
  - 连续两次上屏间隔 ≤ 10 秒视为同一活跃输入会话，思考停顿或切窗不会拉低均速
  - 60 秒滑动窗口需累计 ≥ 10 字且 ≥ 5 秒才刷新峰值速率，避免单词虚高
  - 单次超过 50 字的粘贴/长短语仅计入输入量，不干扰速率统计
- **多方案与跨平台**：Windows 提供一键安装脚本，自动识别并无损合并白霜拼音、雾凇拼音、朙月拼音、各类双拼等方案；核心 Lua 与 HTML 同样适用于 macOS 鼠须管（Squirrel）与 Linux `fcitx5-rime`。

---

## 快速开始

> **环境要求**：推荐使用 **小狼毫 0.15.0 及以上版本**（内置支持 `*模块名` 语法的 `librime-lua`）。

### 方式一：Windows 一键安装（推荐）

1. 前往本仓库右侧 [Releases](../../releases) 下载最新的 `weasel-input-stats.zip` 并解压。
2. 双击运行 **`一键安装.bat`**。
3. 按提示回车确认小狼毫用户目录和启用的输入方案，脚本会自动：
   - 复制 `lua/input_stats.lua` 与 `stats/dashboard.html`（已存在统计数据时自动保留，升级无损）
   - 自动备份原有 `<方案ID>.custom.yaml` 并安全合并配置
   - 自动调用 `WeaselDeployer.exe /deploy` 重新部署

### 方式二：手动安装（Windows / macOS 鼠须管 / Linux fcitx5-rime）

1. 打开你的 Rime 用户目录（Windows 可右键任务栏小狼毫图标 →「用户文件夹」）。
2. 将本仓库中的 `lua/input_stats.lua` 放入用户目录的 `lua/` 文件夹。
3. 将本仓库中的 `stats/` 文件夹复制到用户目录根目录。
4. 在你使用的方案补丁文件 `<方案ID>.custom.yaml`（如 `rime_ice.custom.yaml`、`rime_frost.custom.yaml`、`luna_pinyin.custom.yaml`）中添加：

```yaml
patch:
  "engine/translators/+":
    - lua_translator@*input_stats
  "recognizer/patterns/input_stats": "^/(tj|stat|stats)[a-z]*$"
```

> 若 `<方案ID>.custom.yaml` 已存在 `patch:` 和 `"engine/translators/+"`，只需将 `- lua_translator@*input_stats` 追加到该列表下，并补充 `"recognizer/patterns/input_stats"` 一行即可。

5. 重新部署 Rime 即可生效。

---

## 使用说明

### 1. 候选框快捷指令

在中文输入状态下直接输入：

| 触发词 | 展示内容 |
| :--- | :--- |
| `/tj` 或 `/stat` | 总览：今日 / 本周 / 本月 / 速率与码长 / 历史总计 |
| `/tjr` | 今日详情（汉字 / 英数 / 标点构成、上屏次数、有效时长、速率） |
| `/tjz` | 本周汇总 + 近 7 天逐日明细 |
| `/tjy` | 本月汇总、本月速率与本月单日最高纪录 |
| `/tjs` | 速率专项（实时速率、日/周/月/历史均速与峰值、平均码长） |
| `/tjall` | 历史总计、累计活跃天数、连续打卡天数与单日最高纪录 |

### 2. 本地可视化看板

直接用浏览器打开 Rime 用户目录下的 `stats/dashboard.html`，点击右上角「刷新数据」即可实时同步最新统计。

---

## 目录结构

```text
weasel-input-stats/
├── lua/
│   └── input_stats.lua       # Rime Lua 核心采集与候选框展示模块
├── stats/
│   ├── dashboard.html        # 离线可视化统计看板
│   └── stats_data.js         # 初始空数据模板（使用后由 Lua 自动更新）
├── install.ps1               # Windows 安全合并与自动部署脚本
├── 一键安装.bat               # Windows 双击安装入口
├── README.md
└── LICENSE
```

---

## 常见问题

- **为什么纯英文模式下打字没有计入？**  
  当 Rime 切换到纯英文（`ascii_mode`）直出模式时，按键直接交给系统而不经过 Rime 的 `commit_notifier`，属于 Rime 架构限制；中文模式下的中英混输、词库英文及标点均会正常统计。
- **如何卸载？**  
  删除 `<方案ID>.custom.yaml` 中包含 `input_stats` 的配置行（或用安装时自动生成的 `.bak` 文件还原），删除 `lua/input_stats.lua`（如需清空统计可一并删除 `stats/`），然后重新部署小狼毫即可。

## License

[MIT](./LICENSE)
