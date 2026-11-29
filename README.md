# 对手手牌翻面

KARDS 的 KMod 模组。把对手手牌的**卡背换成真实牌面**，对局中直接看到对手手里有什么牌。

![封面](cover.png)

> [!WARNING]
> **用这个模组有被封号的风险，请自己判断要不要装。**
>
> 它改的是客户端在对局里的显示，让你看到本来不该看到的东西。这类行为在 KARDS 的用户协议里属于禁止项，官方有权据此封停账号，而且是那种一次封一批、连坐同 IP 的处理方式。
>
> 装之前想清楚：**账号是你自己的，风险也是你自己的**。作者不对任何封号、删档、连带损失负责。如果你的账号里有舍不得的东西，或者你本来就在申诉期，请不要装。

## 效果

- 对局中，对手手牌区的每张牌不再显示卡背，直接显示牌面
- 自动识别牌的类型：单位牌、法术牌、指令牌，分别使用对应的正面材质
- 可选把整排手牌下移，或调整相机视野（FOV），避免手机竖屏顶部被裁掉
- 自己的手牌不受影响

## 两个版本

同一个模组有两种做法，效果不同，**一次只能启用一个**（在游戏「设置 → Mods」页勾选切换）：

| 版本 | 做法 | 牌的位置 | 画面 |
|---|---|---|---|
| **视野版**（默认发布） | 把相机 FOV 从 90 开到 110 | 不动 | 稳定，不抖 |
| **下移版** | 每 tick 把整排手牌往屏幕中间推 | 改变 | 牌会上下跳动 |

下移版文件名是 `hand_leak_flip_move.kmod`，id 也不同（`hand_leak_flip_move`），可以和视野版一起放在 mods 目录里，按需启用。

牌多超出屏幕左右边缘时，两个版本都压不回来——那是横排间距问题，不是视野问题。

## 安装

### Android

1. 用 [KMod Launcher](https://github.com/CCB-TEAM/KMod-Launcher) 的「模组」页选择本地 `.kmod` 文件安装，装好后会自动启用
2. 或者手动：把 `hand_leak_flip.kmod` 放进

   ```
   /sdcard/Android/media/com.android1939.kardsapk/kmod/mods/
   ```

   然后编辑同级的 `kmod/state.json`，把 id 加进 `enabled` 数组：

   ```json
   {"enabled": ["hand_leak_flip"]}
   ```

   文件不存在就自己建一个。也可以在游戏里「设置 → Mods」页勾选。

3. 重启游戏生效

### Windows

需要 [KMod-Loader-Windows](https://github.com/CCB-TEAM/KMod-Loader-Windows)：把 `.kmod` 放进加载器的 mods 目录，在配置文件里启用，然后启动游戏。

> Windows 端未实测。`main.lua` 只用了跨平台的 kmod Lua API（`FindAllOf` / `GetMaterial` / `SetMaterial` / `SetVisibility` / `PlayerCameraManager.DefaultFOV`），没有平台专有调用，理论上两个平台行为一致。如果你在 Windows 上跑了，欢迎提 issue 反馈。

## 配置

改 `main.lua` 开头的常量，然后重新打包：

| 常量 | 默认 | 说明 |
|---|---|---|
| `REVEAL` | `true` | 总开关，关掉就完全不动手牌 |
| `TICK_MS` | `500` | 扫描间隔（毫秒） |
| `MOVE` | `false` | 每 tick 硬改 actor 世界坐标把牌下移。**会抖**，默认关 |
| `DROP_Y` | `70.0` | 纵向偏移量，正数为主观方向下移 |
| `LAYOUT` | `false` | 按行列重排手牌，牌多时压缩横向间距 |
| `FOV_ON` | `true` | 调整相机视野，一次写入不抖动 |
| `FOV_TARGET` | `110.0` | 目标 FOV，原生 90。牌被顶部裁就往上调 |

### 关于抖动

`MOVE=true` 时每 50 ms 会把牌的位置往目标推一次，而游戏的 `Timeline` 动画每帧又把它拉回原位。两边抢写，抽牌重排时表现为牌上下乱跳。

默认方案是 **`MOVE=false` + `FOV_ON=true`**：完全不碰牌的位置，只把相机视野从 90 开到 110，让整排手牌落进视锥里。一次写入，之后游戏所有东西按新视锥投影，没有可抖动的东西。

FOV 不够就调到 120。视野开太大画面会显得远，自己找平衡。

## 兼容性

| 项 | 值 |
|---|---|
| 游戏版本 | KARDS 1.61.27596（UE 5.6） |
| 引擎 | Unreal Engine 5.6 |
| ABI | arm64-v8a |
| 加载器 | kmod loader 0.4.1（release） |
| 实测设备 | OPPO PJB110 / Android 14（API 34） |

游戏更新后如果手牌字段改名，模组会打印 `PROBE: none` 并且不生效。把 `kmod/logs/kmod.log` 发到 issue 里。

## 日志

运行日志在：

```
/sdcard/Android/media/com.android1939.kardsapk/kmod/logs/kmod.log
```

关键行：

```
[FlipOpp] loaded v2.6.0 (kmod) | ...
[FlipOpp] STATS ticks=400 opp=3 armed=3 moved=0/0 fail=0
[FlipOpp] P[1] id=79 now=-58.3/-128.8/63.0 | V2=MID_MI_Card_Ranged | Back=MID_MI_Card_Ranged
```

`opp` 是识别到的对手手牌数，`V2` 和 `Back` 的材质名一致就说明翻面成功。

## 更新日志

**2.6.0**
- 加图标和封面
- 默认方案改为 FOV 调整（不碰牌位置，不抖动）
- 明确声明支持的平台

**2.5.3**
- 首版发布

## 许可

MIT。KARDS 属于其权利人，本项目与其无关联。
