# 鸿绘（HongHui）核心代码讲解 — 写给不懂 ArkTS 的你

这份文档的目标：**假设你完全没写过鸿蒙应用、也不懂 ArkTS 语言**，读完之后也能明白——

1. 一个鸿蒙（HarmonyOS）应用是由哪几部分组成的，是怎么"组装"起来的；
2. 鸿绘这个图片编辑器 App 的每一块核心代码在做什么、为什么这么写；
3. 开发过程中真实踩过的坑，以及它们是怎么被排查和修复的。

阅读顺序建议从头到尾，因为概念是层层递进的：先讲"应用骨架"，再讲"数据模型"，再讲"编辑引擎"，最后讲"界面"。每段代码都来自仓库真实文件（标注了文件路径和行号），没有任何伪代码。

---

## 目录

1. [鸿绘是什么](#1-鸿绘是什么)
2. [预备知识：鸿蒙应用开发的最小知识集](#2-预备知识鸿蒙应用开发的最小知识集)
3. [启动链路：从点击图标到界面出现](#3-启动链路从点击图标到界面出现)
4. [项目目录结构](#4-项目目录结构)
5. [数据模型 EditorTypes.ets：编辑的本质是改数据](#5-数据模型-editortypesets编辑的本质是改数据)
6. [编辑引擎 EditorEngine.ets：应用的大脑](#6-编辑引擎-editorengineets应用的大脑)
7. [界面层 Index.ets：用户看到的一切](#7-界面层-indexets用户看到的一切)
8. [开发中的真实踩坑与经验](#8-开发中的真实踩坑与经验)
9. [想继续开发，可以做点什么](#9-想继续开发可以做点什么)

---

## 1. 鸿绘是什么

鸿绘是一个运行在 HarmonyOS 手机上的**图片编辑器**，功能包括：

| 功能 | 说明 |
| --- | --- |
| 打开图片 | 从系统相册挑选一张图片加载进画布 |
| 画笔 / 直线 / 矩形 / 圆 / 椭圆 / 圆点 | 在图片上绘制各种笔迹和图形 |
| 橡皮 | 擦掉画上去的内容（不伤原图） |
| 文字 | 点击画布任意位置，弹出输入框，把文字"盖"在图片上 |
| 水印 | 一键在整个画面上平铺半透明的版权水印 |
| 裁剪 | 拖动边框选择保留区域 |
| 旋转 90° / 水平翻转 / 垂直翻转 | 变换图片方向 |
| 亮度 / 对比度调节 | 逐像素调整画面明暗 |
| 撤销 / 重做 | 撤销上一步；"重做"按钮被设计为**一键重置回初始图片** |
| 保存 | 把编辑结果导出为 JPEG 存回系统图库 |

整个 App 的核心代码只有 **4 个源文件**（外加配置），总共不到 2000 行：

```
entry/src/main/ets/
├── entryability/EntryAbility.ets   （63 行，应用入口，基本是模板代码）
├── pages/Index.ets                 （728 行，界面层：布局、按钮、弹窗、选图、保存）
└── model/
    ├── EditorTypes.ets             （161 行，数据模型：笔迹、状态、枚举）
    └── EditorEngine.ets            （1127 行，编辑引擎：所有编辑逻辑）
```

---

## 2. 预备知识：鸿蒙应用开发的最小知识集

在读代码之前，先花几分钟建立几个概念。这些概念在所有鸿蒙应用里都通用。

### 2.1 ArkTS 与 ArkUI

- **ArkTS** 是鸿蒙的应用开发语言，可以粗略理解为"规则更严格的 TypeScript"（TypeScript 又是"带类型的 JavaScript"）。本项目用的就是它，文件后缀名为 `.ets`。
- **ArkUI** 是鸿蒙的界面框架。它提供 `Button`、`Text`、`Column`、`Canvas` 这些现成的界面"积木"，你用代码把它们拼成页面。

"规则更严格"体现在哪？举两个例子，后面读代码会反复遇到：

- 每个变量都必须声明类型：`const w: number = 100`（`w` 是一个数字）。不写类型、或者用模糊的 `any` 类型，编译直接报错。
- 创建对象必须按"图纸"来：先声明一个 `class`（类，即对象的图纸），再 `new` 出实例。不能凭空写一个 `{ x: 1, y: 2 }`。

这套严格规则的好处是：错误在**编译阶段**就被拦下，而不是等到用户手机上运行时才崩溃。

### 2.2 一个鸿蒙应用的四个组成部分

任何一个鸿蒙应用都由四样东西组成，鸿绘也不例外：

| 组成部分 | 鸿绘中对应的文件 | 作用（白话） |
| --- | --- | --- |
| ① 配置清单 | `entry/src/main/module.json5` | 应用的"户口本"：叫什么名字、入口在哪、能在什么设备上跑 |
| ② 能力入口 | `ets/entryability/EntryAbility.ets` | 应用启动的"舞台监督"：负责创建窗口、把页面装进窗口 |
| ③ 页面 | `ets/pages/Index.ets` | 用户真正看到的界面 |
| ④ 页面登记表 | `resources/base/profile/main_pages.json` | 告诉系统本应用一共有哪些页面 |

### 2.3 声明式 UI：先描述，后渲染

ArkUI 是"声明式"界面框架。意思是：你**不用**写"先创建一个按钮，再把它添加到屏幕上，再给它设置宽度"这种一步步的操作命令；而是**一次性描述**"这个页面长什么样"——框架自己去创建和刷新。

描述写在 `build()` 方法里。`Index.ets` 最外层就是这个结构：

```ets
@Entry
@Component
struct Index {
  build() {
    Column() {          // 竖着排的一列容器
      Text('鸿绘')      // 一段文字
      Button('打开')    // 一个按钮
    }
  }
}
```

上面几个"装饰器"（名字前面带 `@` 的标记）逐一解释：

- `struct Index`：ArkTS 里描述界面的单位叫"自定义组件"，用 `struct` 声明。
- `@Component`：声明"这是一个自定义组件"。
- `@Entry`：声明"这是应用的入口页面"（一个页面文件里只能有一个）。
- `@State`：标记在成员变量上，意思是"这个变量是界面状态，它一变，界面自动刷新"。这是声明式 UI 的灵魂，[第 7 章](#7-界面层-indexets用户看到的一切)会详细讲。
- `@Builder`：把一段界面描述封装成可复用的"积木"，类似函数，但只能装界面代码。
- `@CustomDialog`：声明"这是一个自定义弹窗"。

### 2.4 Kit：系统能力的"工具箱"

读鸿蒙代码时到处都能看到这种导入语句：

```ets
import { image } from '@kit.ImageKit';
```

意思是：从系统的 **ImageKit（图片工具箱）** 里取出 `image` 这套工具（解码图片、打包图片等）。鸿绘用到的 Kit 一共 5 个：

| Kit | 提供的能力 | 鸿绘用它来 |
| --- | --- | --- |
| `@kit.ImageKit` | 图片解码、位图操作、编码 | 打开图片、亮度对比度逐像素处理、导出 JPEG |
| `@kit.MediaLibraryKit` | 系统相册 | 选图（PhotoViewPicker）、保存回图库 |
| `@kit.CoreFileKit` | 文件读写 | 按文件描述符读写图片文件 |
| `@kit.ArkUI` | 界面框架底层 | 窗口、离屏画布单位常量等 |
| `@kit.PerformanceAnalysisKit` | 日志 | hilog 打日志（调试排错全靠它） |

### 2.5 语法速查表（读代码前扫一眼即可）

| 代码 | 白话解释 |
| --- | --- |
| `const x: number = 1` | 定义一个不可变的数字 `x`，值为 1 |
| `let s: string = 'a'` | 定义一个可变的字符串 `s` |
| `function f(a: Pt): number` | 函数 `f`：接收一个 `Pt`，返回一个数字 |
| `class Pt { x: number = 0 }` | 定义"类"（对象图纸）`Pt`，每个实例都有成员 `x` |
| `new Pt(3, 4)` | 按图纸造出一个具体实例（对象） |
| `enum ToolKind { BRUSH = 1 }` | 枚举：一组有名字的整数常量，`ToolKind.BRUSH` 就是 1 |
| `private` | 私有：只有本类内部的方法能访问 |
| `p: Pt \| undefined` | 变量 `p` 可能是一个点，也可能"还不存在"（undefined）。用之前必须检查 |
| `async / await` | "这件事要花时间（比如读文件），先等它做完，等待期间不卡界面" |
| `onDirty: () => void` | 回调：把"一个无参数无返回的函数"存起来，需要时由对方调用。相当于留个电话号码 |
| `(a: Pt, b: Pt) => a.x + b.x` | 箭头函数：一个匿名的临时函数 |
| `arr.push(x)` / `arr.pop()` | 数组末尾追加 / 取出末尾元素（先进后出 = 栈） |
| `arr.shift()` | 取出数组开头元素（队列行为，用于限制历史长度） |
| `Record<number, Pt>` / `Map` | 键值对容器：按键存取值 |

---

## 3. 启动链路：从点击图标到界面出现

这一章回答一个问题：**用户在桌面点了一下"鸿绘"图标，到看见编辑界面，中间发生了什么？** 整条链路涉及 3 个文件，一共也就几十行有效代码——但它定义了鸿蒙应用的基本启动模式，值得逐行看懂。

### 3.1 第一步：系统读"户口本" module.json5

`entry/src/main/module.json5`（节选）：

```json5
{
  "module": {
    "name": "entry",
    "type": "entry",                    // 主模块（应用本体）
    "mainElement": "EntryAbility",      // 应用启动后先进入哪个"能力"
    "deviceTypes": [ "phone" ],         // 只在手机形态设备上运行
    "pages": "$profile:main_pages",     // 页面登记表的位置
    "abilities": [
      {
        "name": "EntryAbility",
        "srcEntry": "./ets/entryability/EntryAbility.ets",  // 入口能力的代码文件
        "label": "$string:EntryAbility_label",              // 桌面图标下的名字（"鸿绘"）
        "skills": [
          {
            "entities": [ "entity.system.home" ],
            "actions": [ "ohos.want.action.home" ]
          }
        ]
      }
    ]
  }
}
```

关键在最后那个 `skills`：`entity.system.home` + `ohos.want.action.home` 的组合，含义是"**我可以响应'回到桌面主页'这个动作**"——这正是桌面图标点击时系统发出的请求。系统就是靠这条声明，知道点击图标后该拉起 `EntryAbility`。

> 名词解释：**Ability（能力）** 是鸿蒙应用的基本调度单元，负责"生命周期"管理（什么时候创建、什么时候切后台、什么时候销毁）。带界面的叫 **UIAbility**。鸿绘只有一个 UIAbility，即 `EntryAbility`，这是最简单的"单 Ability 应用"结构。

### 3.2 第二步：入口能力创建窗口并装载页面

`entry/src/main/ets/entryability/EntryAbility.ets`（节选，模板代码只保留了主干）：

```ets
import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';

export default class EntryAbility extends UIAbility {

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    // 应用进程创建时调用。鸿绘这里只设置了一下颜色模式
    this.context.getApplicationContext().setColorMode(
      ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    // 主窗口创建完成时调用 —— 这是关键一步
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        // 装载失败（比如页面路径写错）
        return;
      }
      // 装载成功，页面开始显示
    });
  }

  onForeground(): void { /* 切到前台 */ }
  onBackground(): void { /* 退到后台 */ }
}
```

`UIAbility` 的生命周期回调按顺序是：`onCreate`（进程创建）→ `onWindowStageCreate`（窗口就绪）→ `onForeground`（进入前台），退出时反向走 `onBackground` → `onWindowStageDestroy` → `onDestroy`。

`windowStage.loadContent('pages/Index', ...)` 这一行做了两件事：

1. 把 `'pages/Index'` 这个字符串当作**页面路由**，去页面登记表里查它对应哪个源文件；
2. 把查到的页面渲染出来，装进主窗口。

注意：这里传的是**字符串**，不是直接 `import Index`。字符串和文件之间的对应关系由下一节的登记表维护——这是鸿蒙页面路由的核心机制。

### 3.3 第三步：页面登记表 main_pages.json

`entry/src/main/resources/base/profile/main_pages.json`（完整内容）：

```json
{
  "src": [ "pages/Index" ]
}
```

`"src"` 数组里登记的每一项都是一个页面的"路由名"。规则是：**路由名 = 源文件的相对路径（去掉 `.ets` 后缀）**。`"pages/Index"` 对应 `entry/src/main/ets/pages/Index.ets`。

这条规则必须三处严格一致，缺一不可：

1. `loadContent('pages/Index')` 里的字符串；
2. `main_pages.json` 里登记的 `"pages/Index"`；
3. 磁盘上的文件 `ets/pages/Index.ets`。

任何一处对不上，应用不会报编译错误，而是**启动后白屏**——页面找不到，什么都不显示。这是新手最常踩的坑之一，所以单独提出来讲。

### 3.4 完整链路回顾

```
用户点击桌面图标
      │
      ▼
系统读取 module.json5 ──► skills 声明了 home 入口 ──► 拉起 EntryAbility
      │
      ▼
EntryAbility.onCreate()            （应用初始化）
      │
      ▼
EntryAbility.onWindowStageCreate() （窗口就绪）
      │  windowStage.loadContent('pages/Index')
      ▼
查 main_pages.json ──► 'pages/Index' → ets/pages/Index.ets
      │
      ▼
Index 组件的 build() 执行 ──► 界面渲染上屏
```

---

## 4. 项目目录结构

把整个工程展开，重点文件标注如下（省略了模板生成但未被业务使用的部分）：

```
HongHui/
├── build-profile.json5                  # 工程级构建配置（SDK 版本、签名等）
├── oh-package.json5                     # 依赖包描述（本应用无第三方依赖）
└── entry/                               # 主模块（应用本体）
    ├── build-profile.json5              # 模块级构建配置
    └── src/main/
        ├── module.json5                 # ③ 配置清单（第 3 章讲过）
        ├── ets/
        │   ├── entryability/
        │   │   └── EntryAbility.ets     # ② 应用入口（第 3 章讲过）
        │   ├── pages/
        │   │   └── Index.ets            # ③ 界面层（第 7 章详解）
        │   └── model/
        │       ├── EditorTypes.ets      # 数据模型（第 5 章详解）
        │       └── EditorEngine.ets     # 编辑引擎（第 6 章详解）
        └── resources/                   # 资源目录
            ├── base/profile/
            │   ├── main_pages.json      # ④ 页面登记表（第 3 章讲过）
            │   └── backup_config.json   # 备份扩展能力配置
            ├── base/element/string.json # 文案资源（"鸿绘"等）
            └── base/media/              # 图标等图片资源
```

分层意图非常清晰：

- **model（模型层）**：不含任何界面代码，纯逻辑，可以被任何界面复用；
- **pages（视图层）**：只负责"显示"和"把用户操作翻译成对模型层的调用"；
- 引擎与界面之间通过**回调**通信（`onDirty`、`onRequestText`），尽量减少耦合。

这个"逻辑与界面分离"的结构，就是鸿绘虽然功能不少、代码却依然好读的原因。

---

## 5. 数据模型 EditorTypes.ets：编辑的本质是改数据

> 文件：`entry/src/main/ets/model/EditorTypes.ets`（共 161 行）

### 5.1 一个核心认知

图片编辑器看起来是在"改图片"，但在鸿绘的架构里，**编辑的本质是改数据**：

- 屏幕上画的每一笔、每个形状、每段文字，都是一个**数据对象**（`OverlayObject`）；
- 图片的方向、明暗、裁剪范围，是另一组**状态数据**（`EditState`）；
- 所谓"撤销"，就是回退到之前保存过的数据快照；
- 所谓"保存导出"，就是把当前数据**渲染**成一张新图片。

想明白这一点，整个应用的设计就豁然开朗了。

### 5.2 两个枚举：工具 vs 产物

文件开头定义了两个枚举：

```ets
// entry/src/main/ets/model/EditorTypes.ets:1
export enum ToolKind {          // 用户手里拿的"工具"
  NONE = 0,                     // 选择（平移浏览）
  BRUSH = 1,                    // 画笔
  ERASER = 2,                   // 橡皮
  LINE = 3, RECT = 4, CIRCLE = 5, ELLIPSE = 6,   // 直线/矩形/圆/椭圆
  DOT = 7,                      // 圆点
  TEXT = 8,                     // 文字
  CROP = 9,                     // 裁剪
  ADJUST = 10                   // 亮度对比度调节
}

export enum OverlayKind {       // 画布上实际存在的"东西"
  STROKE = 0,                   // 自由曲线（画笔画出来的）
  LINE = 1, RECT = 2, CIRCLE = 3, ELLIPSE = 4, DOT = 5,
  TEXT = 6,                     // 文字
  WATERMARK = 7                 // 水印
}
```

为什么"工具"和"产物"要分成两个枚举，而不是合用一个？因为它们不是一一对应的：

- **一种产物可以来自多种工具**：直线、矩形、圆、椭圆工具画出来的东西，本质都是"带两个坐标点的图形对象"；
- **有的工具不产生任何产物**：橡皮只会"删掉"已有产物；裁剪和调节改的是 `EditState` 里的裁剪范围和明暗值，画布上的笔迹一个不少；
- **有的产物不由用户画出**：水印是点一下按钮就盖满全图的，它是普通产物，但对应不上任何"绘制工具"。

`export` 关键字表示"这个定义允许其他文件 import 使用"。所有跨文件共享的东西都必须显式 `export`。

### 5.3 两个几何小类：Pt 和 RectD

```ets
// entry/src/main/ets/model/EditorTypes.ets:26
export class Pt {
  x: number = 0;
  y: number = 0;
  constructor(x: number, y: number) {
    this.x = x;
    this.y = y;
  }
}

export class RectD {
  x: number = 0;    // 左上角横坐标
  y: number = 0;    // 左上角纵坐标
  w: number = 0;    // 宽
  h: number = 0;    // 高
  constructor(x: number, y: number, w: number, h: number) { ... }
}
```

`Pt` 是平面上的一个点，`RectD` 是一个矩形（用"左上角 + 宽高"表示，这是计算机图形学里最常见的矩形表示法）。`constructor` 是"构造函数"——`new RectD(0, 0, 100, 50)` 时自动执行，把 4 个参数填进成员变量。

### 5.4 OverlayObject：所有笔迹的统一表示

这是数据模型里最重要的一个类。**无论是一笔画、一个矩形、一段文字还是整片水印，都用同一个类表示**：

```ets
// entry/src/main/ets/model/EditorTypes.ets:50
export class OverlayObject {
  kind: OverlayKind = OverlayKind.STROKE;   // 这是哪种东西（曲线/矩形/文字/水印...）
  color: string = '#FF0000';                // 颜色（'#RRGGBB' 十六进制字符串）
  strokeWidth: number = 6;                  // 线条粗细
  opacity: number = 1;                      // 不透明度（1=完全不透明，0.18=隐约可见）
  text: string = '';                        // 文字内容（只有文字/水印用到）
  fontSize: number = 36;                    // 字号（同上）
  x1: number = 0;  y1: number = 0;          // 起点（或文字的锚点）
  x2: number = 0;  y2: number = 0;          // 终点
  pts: Pt[] = [];                           // 曲线的采样点序列（只有画笔用到）
  measuredWidth: number = -1;               // 文字渲染后的实测宽度（缓存）

  constructor(kind: OverlayKind, color: string, strokeWidth: number, opacity: number) { ... }
```

读法：

- 不同 `kind` 用到的字段不同：画笔曲线只用 `pts`（一串点）；矩形用 `(x1,y1)` 和 `(x2,y2)` 表示对角线两端；文字只用 `(x1,y1)` 做锚点；水印用两个点框出覆盖范围。
- 没用到的字段就保持默认值，**一个类兼容八种产物**，绘制和导出逻辑只需写一遍。

这个类还有一个关键方法 `deepCopy()`（深拷贝）：

```ets
// entry/src/main/ets/model/EditorTypes.ets:71
deepCopy(): OverlayObject {
  const copy: OverlayObject = new OverlayObject(this.kind, this.color, this.strokeWidth, this.opacity);
  copy.text = this.text;
  copy.fontSize = this.fontSize;
  copy.x1 = this.x1;
  // ... 逐个字段复制 ...
  const ptsCopy: Pt[] = [];
  for (let i: number = 0; i < this.pts.length; i++) {
    ptsCopy.push(new Pt(this.pts[i].x, this.pts[i].y));   // 点也要一个个 new
  }
  copy.pts = ptsCopy;
  return copy;
}
```

**为什么必须"深拷贝"？** 这是初学者最容易忽略的点：在 ArkTS/TS 里，`const b = a` 复制的只是"地址"，`a` 和 `b` 仍然指向**同一个**对象，改 `b` 等于改 `a`。撤销功能需要保存"过去的快照"，如果快照和现状共享对象，后续编辑会把历史记录一起改掉，撤销就彻底失灵了。所以快照必须完完全全复制一份——连 `pts` 数组里的每个 `Pt` 都要重新 `new`。这就叫深拷贝。

### 5.5 EditState：一"步"编辑的完整快照

```ets
// entry/src/main/ets/model/EditorTypes.ets:129
export class EditState {
  imgRect: RectD = new RectD(0, 0, 0, 0);  // 当前图片的有效区域（裁剪会改它）
  rotation: number = 0;                    // 累计旋转角度（0/90/180/270）
  flipH: boolean = false;                  // 是否水平翻转
  flipV: boolean = false;                  // 是否垂直翻转
  brightness: number = 0;                  // 亮度值（-100 ~ 100）
  contrast: number = 0;                    // 对比度值（-100 ~ 100）
  overlays: OverlayObject[] = [];          // 画布上所有笔迹的列表

  deepCopy(): EditState { /* 逐字段复制，overlays 里每个对象再各自 deepCopy */ }
}
```

一次"撤销/重做"操作回退的单位，就是一整个 `EditState`。注意它**不包含图片像素本身**——像素放在引擎的 `originalPM`/`workPM` 里（下一章讲），`EditState` 只存"像素之上的参数"（怎么旋转、怎么调亮、画了什么）。这个设计让快照非常轻量，40 步历史也毫无压力。

### 5.6 三个全局常量

```ets
// entry/src/main/ets/model/EditorTypes.ets:155
export const COLOR_PALETTE: string[] = [   // 调色板的 10 种颜色
  '#FFFFFF', '#000000', '#FF4D4F', '#FF7A45', '#FFD666',
  '#52C41A', '#13C2C2', '#1677FF', '#722ED1', '#EB2F96'
];
export const MAX_HISTORY: number = 40;     // 最多保留 40 步历史
export const IMAGE_SIZE_CAP: number = 4096; // 图片最长边超过 4096 像素则自动缩小
```

`IMAGE_SIZE_CAP` 是一个保护措施：4000 万像素的相机原图如果原样载入，逐像素调节亮度时会非常慢，内存也可能吃紧；先按比例缩到 4096 以内，编辑体验就流畅了。

---

## 6. 编辑引擎 EditorEngine.ets：应用的大脑

> 文件：`entry/src/main/ets/model/EditorEngine.ets`（共 1127 行）

引擎是鸿绘最核心的文件。它不知道"按钮"长什么样，也不知道什么是"弹窗"——它只接收指令（加载、画线、旋转、撤销……）和维护数据。这一章按功能逐块拆解。

### 6.1 文件头：导入、常量与三个几何工具函数

```ets
// entry/src/main/ets/model/EditorEngine.ets:1
import { image } from '@kit.ImageKit';                 // 图片位图工具
import { LengthMetricsUnit } from '@kit.ArkUI';        // 画布单位常量（VP / PX）
import { hilog } from '@kit.PerformanceAnalysisKit';   // 日志
import { fileIo } from '@kit.CoreFileKit';            // 文件读写
import { EditState, OverlayKind, OverlayObject, Pt, RectD, ToolKind,
         IMAGE_SIZE_CAP, MAX_HISTORY } from './EditorTypes';

const HH_DOMAIN: number = 0x0A01;      // 日志域（用于过滤本应用日志）
const HH_TAG: string = 'HongHui';      // 日志标签
const MIN_ZOOM: number = 0.2;          // 最小缩放 20%
const MAX_ZOOM: number = 12;           // 最大缩放 1200%
```

接着是三个全局工具函数，后面到处会用到：

```ets
// 两点之间的距离（勾股定理）
function ptDist(a: Pt, b: Pt): number {
  const dx: number = a.x - b.x;
  const dy: number = a.y - b.y;
  return Math.sqrt(dx * dx + dy * dy);
}

// 点 (px,py) 到线段 (ax,ay)-(bx,by) 的最短距离
// 思路：先求点在直线上的投影参数 t，把 t 夹在 [0,1] 内（超出线段就取端点），
//      再算点到投影点的距离
function pointSegDist(px: number, py: number, ax: number, ay: number,
                      bx: number, by: number): number { ... }

// 把"两个对角点"规范成"左上角 + 宽高"的矩形
// （用户从右下往左上拖也能画出正确的矩形）
function normRect(x1: number, y1: number, x2: number, y2: number): RectD {
  return new RectD(Math.min(x1, x2), Math.min(y1, y2),
                   Math.abs(x2 - x1), Math.abs(y2 - y1));
}
```

`pointSegDist` 是橡皮擦命中检测的数学基础：判断"手指有没有擦到某条线"，就是判断"手指到这条线段的距离是否小于容差"。

### 6.2 引擎的骨架：三组核心字段

```ets
// entry/src/main/ets/model/EditorEngine.ets:44
export class EditorEngine {
  // ── 第一组：像素数据（双缓冲） ──────────────────
  private originalPM: image.PixelMap | undefined = undefined;  // 原件（永不修改）
  private workPM: image.PixelMap | undefined = undefined;      // 工作件（屏幕上显示的）
  private appliedB: number = 0;                                // 已应用到 workPM 的亮度
  private appliedC: number = 0;                                // 已应用到 workPM 的对比度

  // ── 第二组：编辑状态与历史 ──────────────────────
  private state: EditState = new EditState();      // 当前状态
  private history: EditState[] = [];               // 撤销栈（存过去的快照）
  private future: EditState[] = [];                // 重做栈（存被撤销的快照）

  // ── 第三组：视图与手势 ────────────────────────
  private vpW: number = 0;      // 画布视口宽（vp 单位）
  private vpH: number = 0;      // 画布视口高
  private baseScale: number = 1;  // 图片"恰好装进画布"的基础缩放
  private zoom: number = 1;       // 用户的双指缩放倍数
  private panX: number = 0;       // 水平平移量
  private panY: number = 0;       // 垂直平移量
  // ... 手势、捏合、裁剪、活动笔迹等约 30 个私有字段 ...

  // ── 对外公开的配置（界面层直接读写） ────────────
  tool: ToolKind = ToolKind.NONE;      // 当前工具
  styleColor: string = '#FF4D4F';      // 画笔颜色
  styleWidth: number = 6;              // 画笔粗细
  styleOpacity: number = 1;            // 不透明度
  eraserRadius: number = 24;           // 橡皮半径
  textSize: number = 36;               // 文字字号
  pendingTextPos: Pt | undefined = undefined;  // 待落文字的锚点
  onDirty: () => void = () => {};      // "数据变了，请重绘" 回调
  onRequestText: () => void = () => {}; // "用户点了画布，请弹输入框" 回调
}
```

三个重点：

**① `PixelMap`（位图）是什么？** 就是"放在内存里的一张图"——一个巨大的像素颜色数组，外加宽高信息。鸿绘的一切图片操作（解码、调亮度、导出）都围绕它进行。

**② 为什么要两张位图（双缓冲）？** `originalPM` 是"底片"，从加载那一刻起**永远不被修改**；`workPM` 是"洗出来的照片"，屏幕上显示的就是它。当你把亮度从 20 改成 50，引擎会**从 originalPM 重新算一遍**写进 workPM——而不是在"已经调亮 20 的图"上继续调。如果重复叠加调整，画质会迅速劣化（亮度丢失、噪点放大），而且无法精确回到任意历史值。`appliedB`/`appliedC` 记录"workPM 当前实际应用的是哪组参数"，避免重复计算。

**③ `onDirty` 回调是引擎与界面的唯一"重绘"通道。** 引擎自己不会画界面，数据一变它只调用 `this.onDirty()`（打电话通知）；界面层把这个电话接到"重绘画布"的函数上（[7.2 节](#72-ui-与引擎的桥接两个回调)）。这样引擎完全不用关心界面细节。

### 6.3 打开图片：loadImage 全流程

```ets
// entry/src/main/ets/model/EditorEngine.ets:122
async loadImage(uri: string): Promise<void> {
  // ① 用文件读写工具打开相册给的 uri，拿到 file 对象
  const file: fileIo.File = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
  let src: image.ImageSource | undefined = undefined;
  try {
    // ② 把文件的 fd（文件描述符，一个数字编号）交给图片工具，创建"图片源"
    src = image.createImageSource(file.fd);

    // ③ 读取原图尺寸
    const info: image.ImageInfo = await src.getImageInfo();
    let dw: number = info.size.width;
    let dh: number = info.size.height;

    // ④ 超长边图片按比例缩小（上限 4096）
    if (dw > IMAGE_SIZE_CAP || dh > IMAGE_SIZE_CAP) {
      const ratio: number = Math.min(IMAGE_SIZE_CAP / dw, IMAGE_SIZE_CAP / dh);
      dw = Math.round(dw * ratio);
      dh = Math.round(dh * ratio);
    }

    // ⑤ 用同一份解码参数，解码出两张一样的位图：原件 + 工作件
    const opts: image.DecodingOptions = {
      editable: true,                       // 必须可编辑，后面才能逐像素写
      desiredSize: { width: dw, height: dh }
    };
    const pmA: image.PixelMap = await src.createPixelMap(opts);   // → originalPM
    const pmB: image.PixelMap = await src.createPixelMap(opts);   // → workPM

    // ⑥ 替换旧图（旧位图显式 release 释放内存，避免泄漏）
    const oldO: image.PixelMap | undefined = this.originalPM;
    const oldW: image.PixelMap | undefined = this.workPM;
    this.originalPM = pmA;
    this.workPM = pmB;
    if (oldO !== undefined) { oldO.release(); }
    if (oldW !== undefined) { oldW.release(); }

    // ⑦ 编辑状态全部归零（新图片 = 新的开始）
    this.state = new EditState();
    this.state.imgRect = new RectD(0, 0, realInfo.size.width, realInfo.size.height);
    this.appliedB = 0;  this.appliedC = 0;
    this.history = [];  this.future = [];
    this.zoom = 1;      this.panX = 0;  this.panY = 0;
    this.applyView();   // 计算基础缩放，让图片恰好装进画布
    this.markDirty();   // 通知界面重绘
  } finally {
    // ⑧ 无论成功失败，都要释放图片源、关闭文件（finally 保证执行）
    if (src !== undefined) { await src.release(); }
    fileIo.closeSync(file);
  }
}
```

值得学习的三个细节：

- **`try...finally`**：`finally` 块无论中间是否抛错都会执行。资源释放（release/close）必须放这里，否则一旦出错，文件句柄和内存就漏掉了。
- **旧资源先保存引用、再替换、最后 release**：`oldO` 先接住旧图，替换完成后再释放。如果先 release 再赋值，中途出错会导致字段指向已释放的位图。
- **`uri` 和 `fd`**：相册不会直接给文件路径（那是用户隐私区），而是给一个 `uri`（统一资源标识符）；`fileIo.openSync` 打开它得到 `file.fd`（文件描述符，内核给打开文件的编号）。图片工具只认 fd。

### 6.4 适应屏幕：applyView 与"contain"缩放

图片尺寸五花八门（4000×3000、1080×1920……），画布尺寸却是固定的，怎么让图片"完整装进"画布？答案是取宽、高两个缩放比例中**较小**的那个：

```ets
// entry/src/main/ets/model/EditorEngine.ets:227
private applyView(): void {
  if (this.vpW <= 0 || this.vpH <= 0) { return; }

  // 旋转 90°/270° 时，宽高要互换着算
  const swap: boolean = this.normRot() % 180 !== 0;
  const w: number = swap ? this.state.imgRect.h : this.state.imgRect.w;
  const h: number = swap ? this.state.imgRect.w : this.state.imgRect.h;

  // 核心一行：contain 缩放 = min(横向能放多大, 纵向能放多大)
  this.baseScale = Math.min(this.vpW / w, this.vpH / h);

  this.zoom = 1;    // 用户缩放归位
  this.panX = 0;     // 平移归位
  this.panY = 0;
}
```

举个数字例子：画布 388×598（vp），图片 866×1300，那么横向比例是 388/866≈0.448，纵向是 598/1300≈0.460。取小的 0.448——图片完整可见，左右恰好贴边，上下留一点空白。这等价于 CSS 里 `object-fit: contain` 的行为，所以叫 contain 逻辑。

`baseScale`（基础缩放）和 `zoom`（用户缩放）是分开存的，最终显示比例是两者相乘：`scale() = baseScale * zoom`（EditorEngine.ets:215）。这样"适应屏幕"重置的只是 zoom，图片本身怎么摆不受影响。

### 6.5 坐标互转：screenToImage / imageToScreen

这是引擎里数学浓度最高的部分，但原理可以一步步推出来。

**为什么需要坐标互转？** 手指报上来的是**屏幕坐标**（"我点在离屏幕左边 100、上边 200 的地方"），而笔迹数据存的是**图片坐标**（"这个点在原图从左数第 350、从上数第 700 的像素位置"）。中间隔着：画布中心的平移（pan）→ 基础缩放 → 用户缩放 → 旋转 → 翻转，共五道变换。把屏幕坐标"还原"回图片坐标，就是把这五道变换**逆着走一遍**：

```ets
// entry/src/main/ets/model/EditorEngine.ets:251
screenToImage(sx: number, sy: number): Pt {
  const rad: number = this.normRot() * Math.PI / 180;   // 旋转角转弧度
  const cosR: number = Math.cos(rad);
  const sinR: number = Math.sin(rad);
  const dx: number = sx - this.vpW / 2 - this.panX;     // ① 去掉画布中心和平移
  const dy: number = sy - this.vpH / 2 - this.panY;
  const ux: number = dx / this.fx();                    // ② 去掉翻转（除以 -1 即反向）
  const uy: number = dy / this.fy();
  const rx: number = ux * cosR + uy * sinR;             // ③ 旋转矩阵的逆（转置）
  const ry: number = -ux * sinR + uy * cosR;
  const s: number = this.scale();                       // ④ 去掉缩放
  return new Pt(rx / s + this.imgCenterX(),             // ⑤ 补回图片中心偏移
                ry / s + this.imgCenterY());
}

imageToScreen(p: Pt): Pt { /* 正着走同样五步，加减对调 */ }
```

为什么③里"逆旋转"的公式长那样？正旋转是 `(dx·cosθ − dy·sinθ, dx·sinθ + dy·cosθ)`；逆变换就是旋转矩阵的转置，加减号对调。不需要会推导，只需要记住模式：**正向变换和逆向变换是同一套矩阵的"镜像"**，代码里两个函数的符号刚好相反，可以对照着看。

这个互转能力是所有"精确交互"的基础：点文字定位锚点、裁剪框换算区域、橡皮命中检测……全都靠它。

### 6.6 撤销与重做：双栈 + 快照

鸿绘的撤销重做是教科书式的"双栈快照"实现：

```ets
// entry/src/main/ets/model/EditorEngine.ets:288
private commit(): void {                 // 每次要"留下可撤销的一步"前调用
  this.history.push(this.state.deepCopy());   // 当前状态拍快照，压入撤销栈
  if (this.history.length > MAX_HISTORY) {    // 超过 40 步，
    this.history.shift();                     // 把最老的快照扔掉
  }
  this.future = [];                     // 一有新编辑，重做栈清空（断了重做的路）
}

async undo(): Promise<void> {           // 撤销
  if (this.history.length === 0) { return; }
  const st: EditState | undefined = this.history.pop();  // 弹出上一份快照
  if (st === undefined) { return; }
  this.future.push(this.state.deepCopy());   // 当前状态存入重做栈
  this.restoreState(st);                     // 回退到弹出的快照
  await this.ensureAdjust();                 // 亮度/对比度变了就重算位图
  this.markDirty();
}

async redo(): Promise<void> {           // 重做（对称操作）
  if (this.future.length === 0) { return; }
  const st: EditState | undefined = this.future.pop();
  if (st === undefined) { return; }
  this.history.push(this.state.deepCopy());
  this.restoreState(st);
  await this.ensureAdjust();
  this.markDirty();
}
```

配一张状态流转图（数字是快照内容）：

```
编辑前:  history=[A]      state=B      future=[]
undo  :  history=[]       state=A      future=[B]
undo  :  (history 空, 不动)
redo  :  history=[A]      state=B      future=[]
新编辑C: history=[A,B]    state=C      future=[]   ← future 被清空, B 之后无法再重做
```

两个要点：

- **`commit()` 只在"即将改变状态"之前调用**，快照的是改变前的样子。全文件搜索 `commit()` 会发现旋转、翻转、落笔确认、擦除首击、裁剪、水印……每个会改状态的操作都先 `commit()`。
- **为什么撤销后不能"重做"回未来状态后继续编辑？** `this.future = []` 这一行是刻意的：一旦产生新编辑，"未来"就不再成立（重做的前提是历史没有分叉），这是所有支持撤销的编辑器（包括 Photoshop、VS Code）的通用语义。

`restoreState` 里还有一个不起眼但重要的判断：

```ets
private restoreState(st: EditState): void {
  const dimsChanged: boolean = st.imgRect.w !== this.state.imgRect.w || ... ;
  this.state = st;
  this.activeOverlay = undefined;
  if (dimsChanged) {   // 只有图片尺寸/旋转真的变了才重算适配
    this.applyView();
  }
}
```

如果撤销的是"画一笔"，图片尺寸没变，就不必重算缩放——用户正在 300% 放大状态下涂鸦，撤销一笔不应该让视图突然跳回 100%。

### 6.7 一键重置：resetToInitial（"重做"按钮的真身）

按产品需求，鸿绘的"重做"按钮不做传统重做，而是**一键重置回图片刚打开时的样子**（但仍然保留在撤销链里，可以再撤销回去）：

```ets
// entry/src/main/ets/model/EditorEngine.ets:324
async resetToInitial(): Promise<void> {
  const pm: image.PixelMap | undefined = this.workPM;
  if (pm === undefined) { return; }          // 没图就不动

  this.commit();                             // ① 先把"重置前"的状态存入撤销栈

  const info: image.ImageInfo = pm.getImageInfoSync();
  const st: EditState = new EditState();     // ② 造一个全新的空白状态
  st.imgRect = new RectD(0, 0, info.size.width, info.size.height);
  this.state = st;                           // ③ 当前状态 = 全新状态
                                            //    （所有笔迹、旋转、裁剪、明暗全部消失）
  this.activeOverlay = undefined;            // ④ 各类"进行中"的临时状态清空
  this.pendingTextPos = undefined;
  this.lastErasePos = undefined;
  this.cropDragMode = 0;
  this.applyView();                          // ⑤ 重新适配视图
  await this.ensureAdjust();                 // ⑥ 若亮度对比度非 0，从原图重算 workPM
  this.markDirty();
}
```

第⑥步 `ensureAdjust()` 很关键：重置后状态里 brightness/contrast 归零，但 workPM 位图上**还残留着**调亮过的像素。`ensureAdjust` 发现"状态值(0) ≠ 已应用值(appliedB)"，就自动从 originalPM 重算一遍，把位图也洗回原样。这就是双缓冲设计的回报——**位图永远可以由"原图 + 参数"重新推导出来**，状态即真相。

### 6.8 触摸分发：onTouch 与双指捏合

画布的每一次触摸都先进入 `onTouch`。它要同时伺候三类手势：**多指捏合**（缩放）、**单指工具操作**（画线/擦除/平移……）、以及避免两类手势互相"串台"：

```ets
// entry/src/main/ets/model/EditorEngine.ets:587
onTouch(event: TouchEvent): void {
  if (!this.hasImage()) { return; }

  // ① 维护"指针表"：每个手指（按 id 区分）的当前位置
  const changed: TouchObject[] = event.changedTouches;
  for (let i: number = 0; i < changed.length; i++) {
    const t: TouchObject = changed[i];
    if (t.type === TouchType.Down) {
      this.pointers.set(t.id, new Pt(t.x, t.y));      // 手指按下 → 记入表
    } else if (t.type === TouchType.Move) {
      if (this.pointers.has(t.id)) {
        this.pointers.set(t.id, new Pt(t.x, t.y));    // 移动 → 更新位置
      }
    } else {
      this.pointers.delete(t.id);                     // 抬起 → 移出表
    }
  }

  // ② 非裁剪模式下：双指优先
  if (this.tool !== ToolKind.CROP) {
    if (this.pointers.size >= 2) {
      if (!this.pinchActive) { this.startPinch(); }   // 两指 → 进入捏合
      this.updatePinch();
      return;                                         // ← 捏合期间不理会单指工具
    }
    if (this.pinchActive) { this.endPinch(); return; }
    if (this.pinchLatch) {                            // ③ 闩锁：捏合刚结束，
      if (this.pointers.size === 0) {                 //    残留的那根手指不能
        this.pinchLatch = false;                      //    突然变成"画一笔"
      }                                               //    必须等全部抬起才解锁
      return;
    }
  }

  // ④ 单指事件分发给工具处理器
  for (let i: number = 0; i < changed.length; i++) {
    const t: TouchObject = changed[i];
    if (t.type === TouchType.Down) { this.handleDown(t); }
    else if (t.type === TouchType.Move) { this.handleMove(t); }
    else if (t.type === TouchType.Up) { this.handleUp(t); }
  }
  this.markDirty();
}
```

`pinchLatch`（捏合闩锁）是经验性的防呆设计：用户双指缩放结束时常常**不是两根手指同时离开屏幕**——先抬一根、隔半秒再抬另一根。没有闩锁的话，剩下的那根手指会瞬间被当成"落笔"，在图上戳出一个不想要的点。有了闩锁，捏合结束后的残留手指只会平移画面，直到全部抬起才恢复工具响应。

捏合本身（`startPinch`/`updatePinch`，EditorEngine.ets:544）的算法要点：

- `zoomAt(锚点, 比例)` 缩放时**以锚点为中心**——先用 `screenToImage` 记下双指中点对应图片上的哪个点，缩放后再把该点平移回手指位置。这样放大哪里，哪里就"钉在原地"，符合直觉；
- 每帧都**从捏合开始时的基准值**（`pinchZoom0` 等）重算，而不是在上一帧基础上累乘——避免浮点误差累积导致漂移；
- `zoomAt` 内部把 zoom 夹在 `MIN_ZOOM(0.2)` 和 `MAX_ZOOM(12)` 之间。

### 6.9 单指手势：handleDown / handleMove / handleUp

三个函数按"按下 → 移动 → 抬起"接力。`handleDown`（EditorEngine.ets:636）按工具分发：

```ets
private handleDown(t: TouchObject): void {
  this.dragStart = new Pt(t.x, t.y);        // 记录起点（后续判断"是不是轻点"要用）
  this.dragLast = new Pt(t.x, t.y);
  this.dragMoved = false;

  if (this.tool === ToolKind.CROP) {        // 裁剪：交给裁剪专用的命中逻辑
    this.cropDown(t.x, t.y);
    return;
  }
  if (this.tool === ToolKind.NONE || this.tool === ToolKind.ADJUST
      || this.tool === ToolKind.TEXT) {     // 这三种工具下，单指 = 平移画面
    this.panning = true;
    this.panStartX = this.panX;
    this.panStartY = this.panY;
    return;
  }

  const p: Pt = this.screenToImage(t.x, t.y);   // 统一换成图片坐标

  if (this.tool === ToolKind.BRUSH) {
    // 画笔：立刻创建一个曲线对象，作为"进行中的笔迹"（activeOverlay）
    const ov: OverlayObject = new OverlayObject(OverlayKind.STROKE,
        this.styleColor, this.styleWidth, this.styleOpacity);
    ov.pts.push(new Pt(p.x, p.y));
    this.activeOverlay = ov;
  } else if (this.tool === ToolKind.ERASER) {
    this.eraseCommitted = false;            // 本次擦除还没 commit 过
    this.eraseAt(p);                        // 按下即刻擦
  } else if (this.tool === ToolKind.DOT) {
    this.commit();                          // 圆点是"点一下就完成"，直接提交历史
    const ov: OverlayObject = new OverlayObject(OverlayKind.DOT, ...);
    ov.x1 = p.x;  ov.y1 = p.y;
    this.state.overlays.push(ov);
  } else {
    // 直线/矩形/圆/椭圆：同属"拖拽出两点的图形"，先建对象，等 Move 更新终点
    let kind: OverlayKind = OverlayKind.LINE;
    if (this.tool === ToolKind.RECT)   { kind = OverlayKind.RECT; }
    if (this.tool === ToolKind.CIRCLE) { kind = OverlayKind.CIRCLE; }
    if (this.tool === ToolKind.ELLIPSE){ kind = OverlayKind.ELLIPSE; }
    const ov: OverlayObject = new OverlayObject(kind, ...);
    ov.x1 = p.x;  ov.y1 = p.y;  ov.x2 = p.x;  ov.y2 = p.y;
    this.activeOverlay = ov;
  }
}
```

`handleMove`（EditorEngine.ets:684）的核心思路是**区分"进行中"和"已完成"**：

- 画笔：`activeOverlay.pts` 里持续追加采样点，但有一个**2.5 屏幕像素的采样间隔**——移动距离小于它就不记点。一秒几十次 move 事件全记的话，点会密到浪费内存，曲线也没更平滑；
- 直线等图形：只更新 `x2/y2` 终点，实时预览；
- 橡皮：持续 `eraseAt`；
- 平移：`panX = panStartX + (t.x - dragStart.x)`，画面跟手。

`handleUp`（EditorEngine.ets:714）负责"收尾定性"——尤其是判断**这一下到底是"拖拽"还是"轻点"**：

```ets
private handleUp(t: TouchObject): void {
  if (this.tool === ToolKind.CROP) { this.cropDragMode = 0; return; }

  // 文字工具：抬手时若手指没怎么移动（<10px），判定为"点击"，请求弹输入框
  if (this.tool === ToolKind.TEXT) {
    this.panning = false;
    const d: number = ptDist(new Pt(t.x, t.y), this.dragStart);
    if (d < 10 && this.pendingTextPos === undefined) {
      this.pendingTextPos = this.screenToImage(t.x, t.y);  // 记下落字锚点
      this.onRequestText();                                // 打电话给界面："该弹窗了"
    }
    return;
  }

  if (this.panning) { this.panning = false; return; }   // 平移结束，与笔迹无关

  // 图形/画笔收尾：太小的拖拽（<3px）视为手抖，不产生笔迹
  if (this.activeOverlay !== undefined) {
    const ov: OverlayObject = this.activeOverlay;
    let ok: boolean = true;
    if (ov.kind !== OverlayKind.STROKE) {
      const dx: number = (ov.x2 - ov.x1) * this.scale();
      const dy: number = (ov.y2 - ov.y1) * this.scale();
      ok = Math.sqrt(dx * dx + dy * dy) > 3;
    }
    if (ok) {
      this.commit();                      // 落笔前先留撤销快照
      this.state.overlays.push(ov);       // 正式进入笔迹列表
    }
    this.activeOverlay = undefined;       // "进行中"清空
  }
}
```

注意"文字"分支里 `d < 10` 的判定：`dragStart` 是按下时的坐标，抬手距离它不到 10 屏幕像素才算点击。**这个分支的顺序曾经是一个真实 bug 的罪魁祸首**——详见[第 8.4 节](#84-案例文字工具点了没反应分支死代码)。

### 6.10 文字工具：pendingTextPos + 回调弹窗

文字落点定在引擎里，但**输入文字必须靠界面的弹窗**（引擎没有界面能力）。鸿绘用"锚点暂存 + 回调请求 + 事后回填"三段式衔接：

```
① handleUp 判定"点击"
      │  this.pendingTextPos = screenToImage(...)   ← 锚点先存在引擎
      │  this.onRequestText()                        ← 打电话给界面
      ▼
② 界面层（Index.ets）接到电话 → textDialog.open() 弹出输入框
      │  用户输入"你好"，点确定
      ▼
③ 界面层调用 engine.addText('你好')
      │  引擎从 pendingTextPos 取回锚点，创建 TEXT 对象
      ▼
④ 若用户点取消/关闭弹窗
      │  界面层调用 engine.clearPendingText()
      │  锚点作废，下次点击重新开始
```

引擎侧的两端：

```ets
// entry/src/main/ets/model/EditorEngine.ets:435
addText(text: string): void {
  if (this.pendingTextPos === undefined) { return; }   // 没有锚点 = 不该有文字
  this.commit();                                       // 可撤销的一步
  const ov: OverlayObject = new OverlayObject(OverlayKind.TEXT, this.styleColor, 1, this.styleOpacity);
  ov.text = text;
  ov.fontSize = this.textSize;
  ov.x1 = this.pendingTextPos.x;                       // 回填锚点
  ov.y1 = this.pendingTextPos.y;
  this.state.overlays.push(ov);
  this.pendingTextPos = undefined;                     // 锚点用完即弃
  this.markDirty();
}

clearPendingText(): void {
  this.pendingTextPos = undefined;                     // 取消：锚点作废
}
```

`pendingTextPos` 用完必须清空，否则下次弹窗会把文字盖到老位置上。

### 6.11 橡皮：eraseAt 与命中检测

橡皮的语义是"划过哪个**笔迹**就删哪个笔迹，图片本身不受影响"：

```ets
// entry/src/main/ets/model/EditorEngine.ets:751
private eraseAt(p: Pt): void {
  const tol: number = this.eraserRadius / this.scale();  // 屏幕半径换算成图片坐标半径
  let removed: boolean = false;
  const kept: OverlayObject[] = [];
  const list: OverlayObject[] = this.state.overlays;
  for (let i: number = 0; i < list.length; i++) {
    if (!this.overlayHit(list[i], p, tol)) {   // 没被擦到 → 保留
      kept.push(list[i]);
    } else {
      removed = true;                          // 被擦到 → 不进 kept，等于删除
    }
  }
  if (removed) {
    if (!this.eraseCommitted) {   // 一次连续擦拭只 commit 一次
      this.commit();              // （从擦第一个笔迹前留下快照）
      this.eraseCommitted = true;
    }
    this.state.overlays = kept;   // 整表替换
  }
}
```

实现思路是"**过滤重建**"：遍历所有笔迹，被橡皮碰到的不要，其余的装进新数组 `kept`，最后一次赋值替换旧列表。比"边遍历边删除"安全（删除会打乱遍历的下标）。

`overlayHit`（EditorEngine.ets:772）先用笔迹的外包矩形做**粗筛**（距离外包框都够不着就免算），再按类型**精判**：曲线要逐段算"点到线段距离"（用 6.1 节的 `pointSegDist`），单点比半径，矩形/圆等直接用外框判定。这是标准的"粗筛 + 精判"两层检测，图形学里非常常见——多数情况在粗筛就结束了，性能好。

另一个细节：`eraseCommitted` 标志保证**一次连续的擦拭动作只产生一条撤销记录**。没有它的话，擦一条曲线要移动几十次，每次都 commit，撤销时就得按几十次才能退回——体验灾难。

### 6.12 裁剪：8 种拖拽模式

进入裁剪工具后画面出现一个白色边框（`enterCropMode` 默认框住图片中央 88% 的区域）。`cropDown`（EditorEngine.ets:796）根据手指落点判定拖拽模式：

| 落点位置 | cropDragMode | 拖拽效果 |
| --- | --- | --- |
| 左上角手柄（22px 内） | 2 | 固定右下角，拖左上 |
| 右上角手柄 | 3 | 固定左下角，拖右上 |
| 左下角手柄 | 4 | 固定右上角，拖左下 |
| 右下角手柄 | 5 | 固定左上角，拖右下 |
| 框内 | 1 | 整体平移裁剪框 |
| 框外 | 6 | 从当前点重新拉一个新框 |
| 无 | 0 | 不响应 |

```ets
// 节选：角手柄判定（四个角是对称的，只看左上角这一支）
private cropDown(sx: number, sy: number): void {
  const H: number = 22;                       // 手柄热区半径（屏幕像素）
  const cr: RectD = this.cropRect;            // 当前的裁剪框（屏幕坐标）
  const tl: Pt = new Pt(cr.x, cr.y);          // 左上角
  // ... tr / bl / br 分别是其余三角 ...
  this.cropStartRect = new RectD(cr.x, cr.y, cr.w, cr.h);  // 记录拖前状态

  if (ptDist(new Pt(sx, sy), tl) <= H) { this.cropDragMode = 2; }
  // ... 其余角、框内、框外的判定 ...
}
```

点「确认裁剪」时 `applyCrop`（EditorEngine.ets:489）完成实质动作：

```ets
applyCrop(): boolean {
  // ① 裁剪框是屏幕坐标，换算回图片坐标
  const cr: RectD = this.cropRect;
  const p1: Pt = this.screenToImage(cr.x, cr.y);
  const p2: Pt = this.screenToImage(cr.x + cr.w, cr.y + cr.h);
  // ② 夹回图片范围内（不允许裁出图外）
  // ③ 宽高各不足 8 像素 → 返回 false（界面层提示"裁剪区域太小"）
  if (w < 8 || h < 8) { return false; }
  // ④ commit + 修改 imgRect（把"有效区域"改成裁剪框）
  this.commit();
  this.state.imgRect = new RectD(Math.round(x1), Math.round(y1), Math.round(w), Math.round(h));
  this.applyView();    // 尺寸变了，重新适配
  this.markDirty();
  return true;
}
```

注意：**裁剪不裁像素**。它只是把 `state.imgRect`（图片的有效区域）改小了，渲染和导出时按 `imgRect` 裁着画而已。原图一个字节都没动，所以撤销裁剪可以瞬间完整恢复——这正是"状态即真相"架构的另一个红利。

### 6.13 亮度与对比度：逐像素公式

`applyAdjust`（EditorEngine.ets:402）是引擎里唯一"真正动像素"的地方，值得整段细读：

```ets
private async applyAdjust(): Promise<void> {
  const src: image.PixelMap | undefined = this.originalPM;   // 永远从原图读
  const dst: image.PixelMap | undefined = this.workPM;       // 永远往工作图写
  if (src === undefined || dst === undefined) { return; }

  // ① 把原图的像素字节全部读进一块内存缓冲区
  //    每个像素 4 字节：蓝、绿、红、不透明度（BGRA 排列）
  const buf: ArrayBuffer = new ArrayBuffer(src.getPixelBytesNumber());
  await src.readPixelsToBuffer(buf);

  const b: number = this.state.brightness;    // 亮度 -100 ~ 100
  const c: number = this.state.contrast;      // 对比度 -100 ~ 100
  if (b !== 0 || c !== 0) {
    const arr: Uint8Array = new Uint8Array(buf);   // 用字节视角操作同一块内存
    const bAdd: number = b * 2.55;                 // 亮度：-100~100 → -255~255
    const cF: number = (259 * (c + 255)) / (255 * (259 - c));  // 对比度系数
    for (let i: number = 0; i < arr.length; i += 4) {  // 每次跳 4 字节 = 1 个像素
      let v0: number = arr[i] + bAdd;           // 蓝 + 亮度偏移
      let v1: number = arr[i + 1] + bAdd;       // 绿
      let v2: number = arr[i + 2] + bAdd;       // 红
      if (c !== 0) {                            // 对比度：以中灰 128 为支点缩放
        v0 = cF * (v0 - 128) + 128;
        v1 = cF * (v1 - 128) + 128;
        v2 = cF * (v2 - 128) + 128;
      }
      arr[i]     = v0 < 0 ? 0 : (v0 > 255 ? 255 : v0);   // 夹回 0~255
      arr[i + 1] = v1 < 0 ? 0 : (v1 > 255 ? 255 : v1);
      arr[i + 2] = v2 < 0 ? 0 : (v2 > 255 ? 255 : v2);
      // 第 4 字节（不透明度）不动
    }
  }
  await dst.writeBufferToPixels(buf);   // ② 一次性写回工作图
  this.appliedB = b;                    // ③ 记账："工作图当前应用的就是这组值"
  this.appliedC = c;
}
```

三个理解要点：

- **亮度是加法，对比度是乘法**。亮度给每个通道加一个固定偏移（`b*2.55` 把百分比换算成 0~255 尺度）；对比度以**中灰 128 为支点**把颜色往两边拉开或压向中间。`259(c+255)/(255(259-c))` 是经典的对比度系数公式（259 是经验常数），c=0 时系数恰好为 1（不变）。
- **`Uint8Array` 是"字节视角"**。同一块 `ArrayBuffer` 内存，用 `Uint8Array` 包装后就能按下标逐字节读写。`arr[i]` 读出来自动是 0~255 的数字，赋值时自动截断回这个范围。
- **整读整写，不在位图上逐点读写**。`readPixelsToBuffer`/`writeBufferToPixels` 各只调一次，中间的循环全在普通内存里跑——这比逐像素调用位图 API 快几个数量级。

外面再包一层"参数没变就不算"的缓存（`ensureAdjust`，EditorEngine.ets:395）：撤销/重置时如果明暗参数和 `appliedB/appliedC` 一致，直接跳过这段重计算。

### 6.14 水印：addWatermark 与平铺算法

水印对象本身很简单——一个覆盖全图、半透明、带固定文字的 `OverlayObject`：

```ets
// entry/src/main/ets/model/EditorEngine.ets:454
addWatermark(): void {
  if (!this.hasImage()) { return; }
  this.commit();                                  // 可撤销
  const r: RectD = this.state.imgRect;
  const ov: OverlayObject = new OverlayObject(OverlayKind.WATERMARK, '#FFFFFF', 1, 0.18);
  ov.text = '© 鸿绘 · 版权所有';                    // 固定文案（写死在引擎里）
  ov.fontSize = Math.max(14, Math.round(Math.max(r.w, r.h) / 16));  // 字号随图片尺寸
  ov.x1 = r.x;          ov.y1 = r.y;              // 两点框住整个图片区域
  ov.x2 = r.x + r.w;    ov.y2 = r.y + r.h;
  this.state.overlays.push(ov);
  this.markDirty();
}
```

两个设计决定：

- `opacity = 0.18`：水印必须"隐约可见"——盖住画面就喧宾夺主了；
- `fontSize = 长边/16`：字号随图片尺寸缩放。4K 图和 720p 图盖同一份水印，视觉密度才一致。

真正有意思的是**绘制阶段**的平铺算法（`drawOverlay` 的 WATERMARK 分支，EditorEngine.ets:967）：

```ets
} else if (ov.kind === OverlayKind.WATERMARK) {
  const cx: number = (ov.x1 + ov.x2) / 2;      // 图片中心
  const cy: number = (ov.y1 + ov.y2) / 2;
  const w: number = ov.x2 - ov.x1;
  const h: number = ov.y2 - ov.y1;
  const diag: number = Math.sqrt(w * w + h * h);   // 对角线长度
  const gapY: number = ov.fontSize * 3.2;          // 行距
  const gapX: number = ov.fontSize * 5;            // 列距
  ctx.font = ov.fontSize + unit + ' sans-serif';
  const rows: number = Math.ceil(diag / gapY) + 1; // 要铺多少行
  for (let row: number = 0; row <= rows; row++) {
    const stagger: number = row % 2 === 0 ? 0 : gapX / 2;  // ① 奇数行右移半格
    const ty: number = -diag / 2 + row * gapY;
    for (let tx: number = -diag / 2 - gapX; tx <= diag / 2 + gapX; tx += gapX) {
      ctx.save();
      ctx.translate(cx + tx + stagger, cy + ty);   // ② 移动到砖块位置
      ctx.rotate(-Math.PI / 6);                    // ③ 原地左旋 30°
      ctx.fillText(ov.text, 0, 0);                 // ④ 在(0,0)写字
      ctx.restore();                               // ⑤ 撤销变换，回到大坐标系
    }
  }
}
```

三个技巧（铺地砖的思路）：

1. **为什么按"对角线"铺而不是按宽高？** 每块水印都要旋转 -30°，旋转后的占位范围比横平竖直时更大。以对角线长度为铺设基准，无论图片什么比例都保证四角无遗漏；
2. **奇偶行错开半格**（`stagger`）：像砌墙一样让相邻行的字不排成呆板的矩阵，这也是各电商图片水印的通用做法；
3. **"移动 → 旋转 → 在原点写字 → 撤销"的循环**：`save()/restore()` 保护了外层坐标系——每块水印都在自己的小坐标系里以 (0,0) 为中心绘制，互不干扰。这是 Canvas 2D 绘制复用性最强的模式。

水印的擦除、撤销、导出与普通笔迹完全一致（它就是一个普通 `OverlayObject`），零特殊处理——统一数据模型的好处再次体现。

### 6.15 渲染：draw() 与 Canvas 变换栈

每帧渲染入口是 `draw(ctx)`（EditorEngine.ets:861），它把"数据"翻译成"像素"：

```ets
draw(ctx: CanvasRenderingContext2D): void {
  if (this.vpW <= 0 || this.vpH <= 0) { return; }

  // ① 清屏，铺深色底
  ctx.clearRect(0, 0, this.vpW, this.vpH);
  ctx.fillStyle = '#1F1F1F';
  ctx.fillRect(0, 0, this.vpW, this.vpH);

  const pm: image.PixelMap | undefined = this.workPM;
  if (pm === undefined) {                       // ② 没图：画占位提示文字
    ctx.fillStyle = '#9A9A9A';
    ctx.font = '15vp sans-serif';
    ctx.textAlign = 'center';
    ctx.fillText('点击「打开」选择图片开始编辑', this.vpW / 2, this.vpH / 2);
    return;
  }

  const rad: number = this.normRot() * Math.PI / 180;
  const s: number = this.scale();
  const r: RectD = this.state.imgRect;
  ctx.save();                                   // ③ 保存当前坐标系
  ctx.translate(this.vpW / 2 + this.panX, this.vpH / 2 + this.panY);  // ④ 原点移到画面中心+平移
  ctx.scale(this.fx(), this.fy());              // ⑤ 翻转（scale(-1,1) 即水平镜像）
  ctx.rotate(rad);                              // ⑥ 旋转
  ctx.scale(s, s);                              // ⑦ 缩放（基础*用户）
  ctx.beginPath();                              // ⑧ 裁剪：只许在图片矩形内绘制
  ctx.rect(-r.w / 2, -r.h / 2, r.w, r.h);
  ctx.clip();

  const pmInfo: image.ImageInfo = pm.getImageInfoSync();
  ctx.drawImage(pm, -r.w / 2 - r.x, -r.h / 2 - r.y,   // ⑨ 画底图（5 参版本！）
                pmInfo.size.width, pmInfo.size.height);
  ctx.translate(-r.w / 2 - r.x, -r.h / 2 - r.y);      // ⑩ 原点挪到图片左上角

  for (let i: number = 0; i < this.state.overlays.length; i++) {   // ⑪ 画所有笔迹
    this.drawOverlay(ctx, this.state.overlays[i], 'vp');
  }
  if (this.activeOverlay !== undefined) {       // ⑫ "进行中"的笔迹也要画（实时预览）
    this.drawOverlay(ctx, this.activeOverlay, 'vp');
  }
  ctx.restore();                                // ⑬ 恢复坐标系
  // ⑭ 裁剪模式的暗角边框、橡皮光标圈等"贴在屏幕上"的装饰在这里画
}
```

④→⑩ 的变换链是全文最需要画图理解的部分，值得用"贴纸"比喻走一遍：

- `translate`：把"原点"（坐标 0,0 的位置）搬到画面中心（再叠加平移量）；
- `scale`/`rotate`：以新原点为中心缩放、旋转**整个坐标系**；
- 之后所有绘制都发生在这个"被搬动过的"坐标系里——图片画在 `(-w/2, -h/2)` 起始的位置，正好以原点为中心；
- `save()/restore()`：像"存档/读档"，把坐标系状态压栈/弹栈。⑬ 一执行，坐标系回到画布左上角原点，后面画暗角就不会跟着旋转。

另一个必讲的点在⑨：**`drawImage` 用的是 5 参数版本**（图片，目标 x，目标 y，目标宽，目标高）。vp 单位的画布上，3 参数版本（只给 x/y 不给宽高）的默认行为与直觉不符（详见[第 8.1 节](#81-案例画布上图片忽大忽小drawimage-的-3-参-vs-5-参)），这是本项目踩过的最隐蔽的一坑。

### 6.16 导出：renderExportPM 与离屏画布

保存时需要生成一张与屏幕显示**完全一致**、但**不含任何界面元素**的成品图。做法是"离屏重画"：

```ets
// entry/src/main/ets/model/EditorEngine.ets:1014
async renderExportPM(): Promise<image.PixelMap> {
  const pm: image.PixelMap | undefined = this.workPM;
  if (pm === undefined) { throw new Error('未加载图片'); }

  const rotN: number = this.normRot();
  const rad: number = rotN * Math.PI / 180;
  const swap: boolean = rotN % 180 !== 0;         // 转 90°/270° 时输出宽高互换
  const r: RectD = this.state.imgRect;
  const outW: number = swap ? r.h : r.w;          // 输出画布 = 图片原始像素尺寸
  const outH: number = swap ? r.w : r.h;

  // ① 创建一块"看不见的画布"（OffscreenCanvas），单位用 PX（像素！）
  const oc: OffscreenCanvas = new OffscreenCanvas(outW, outH, LengthMetricsUnit.PX);
  const octx: OffscreenCanvasRenderingContext2D = oc.getContext('2d', this.exportSettings);

  // ② 与屏幕渲染完全相同的变换链（只是没有 pan/zoom —— 导出永远 1:1）
  octx.save();
  octx.translate(outW / 2, outH / 2);
  octx.scale(this.fx(), this.fy());
  octx.rotate(rad);
  octx.beginPath();
  octx.rect(-r.w / 2, -r.h / 2, r.w, r.h);
  octx.clip();
  octx.drawImage(pm, -r.w / 2 - r.x, -r.h / 2 - r.y);
  octx.translate(-r.w / 2 - r.x, -r.h / 2 - r.y);
  for (let i: number = 0; i < this.state.overlays.length; i++) {
    this.drawOverlayOff(octx, this.state.overlays[i]);   // ③ 笔迹用 px 版绘制函数
  }
  octx.restore();

  // ④ 离屏画布内容 → 新位图
  const outPM: image.PixelMap = await octx.getPixelMap(0, 0, outW, outH);
  return outPM;
}
```

两个与屏幕渲染的关键差异：

1. **单位从 vp 换成 px**（`LengthMetricsUnit.PX`）。屏幕画布用 vp（虚拟像素，一种随设备密度缩放的单位，保证 3 像素密度屏和 2 像素密度屏上视觉大小一致）；导出画布必须用真实像素，成品图在任何设备上看都是一样的绝对尺寸。
2. **笔迹绘制函数换成了 `drawOverlayOff`**。它和 `drawOverlay` 逐行同构，唯一区别是字体单位（`'bold 36px'` vs `'bold 36vp'`）。同一份算法必须维护 vp/px 两套实现——这是 Canvas 双单位机制决定的，也是本项目一个已知的代码重复点。

导出的变换链里**没有 pan/zoom**：用户在屏幕上放大到 300% 只是"看"的问题，导出永远以图片原始分辨率 1:1 输出。

---

## 7. 界面层 Index.ets：用户看到的一切

> 文件：`entry/src/main/ets/pages/Index.ets`（共 728 行）

界面层只有这一个文件，职责三件事：**布局**（界面长什么样）、**交互**（点按钮调引擎）、**系统对接**（选图、保存）。

### 7.1 状态变量：@State 驱动界面刷新

```ets
// entry/src/main/ets/pages/Index.ets:94
@Entry
@Component
struct Index {
  private engine: EditorEngine = new EditorEngine();   // 界面私有的引擎实例

  @State hasImage: boolean = false;        // 有没有加载图片（控制一堆按钮的可用态）
  @State canUndo: boolean = false;         // 撤销按钮可用？
  @State canRedo: boolean = false;         // 重做按钮可用？
  @State busy: boolean = false;            // 是否正在执行耗时操作（锁住全部交互）
  @State zoomPct: string = '100%';         // 状态栏显示的缩放百分比
  @State hintMsg: string = '先打开一张图片'; // 状态栏提示文字
  @State drawColor: string = '#FF4D4F';    // 当前颜色（控制色板高亮圈）
  @State strokeWidth: number = 6;          // 画笔粗细滑杆的值
  @State opacityPct: number = 100;         // 不透明度滑杆的值
  @State eraserSize: number = 24;          // 橡皮大小滑杆的值
  @State textSize: number = 36;            // 字号滑杆的值
  @State adjustBrightness: number = 0;     // 亮度滑杆的值
  @State adjustContrast: number = 0;       // 对比度滑杆的值
  // ...
}
```

`@State` 的机制：**这些变量一被赋新值，引用它们的界面部分自动重新渲染**。比如 `this.busy = true` 一执行，所有写了 `.enabled(!this.busy)` 的按钮立刻变灰。你不需要写任何"手动刷新界面"的代码——这就是 2.3 节说的声明式 UI。

注意区分两类数据：

- **界面状态**（上面这些 `@State`）：按钮亮不亮、滑杆显示多少。放界面层。
- **编辑数据**（笔迹、历史、明暗值）：放引擎里。界面层只在用户操作时把 `@State` 的值**推送**给引擎（如 `this.engine.styleWidth = this.strokeWidth`），或者用 `syncUi()` 把引擎的值**拉回**界面。

### 7.2 UI 与引擎的桥接：两个回调

引擎里定义了两个"电话号码"（`onDirty`、`onRequestText`，见 6.2 节），界面层在 `aboutToAppear`（组件即将显示时调用的生命周期钩子）里把它们接上：

```ets
// entry/src/main/ets/pages/Index.ets:109
aboutToAppear(): void {
  // 引擎说"数据变了" → 界面就重绘画布
  this.engine.onDirty = (): void => {
    this.engine.draw(this.ctx);
  };
  // 引擎说"用户点了画布要加文字" → 界面就弹输入框
  this.engine.onRequestText = (): void => {
    this.textDialog.open();
  };
}
```

`syncUi()` 则是反方向的一次性同步——把引擎的只读状态拉回 `@State`，让按钮和状态栏跟上：

```ets
private syncUi(): void {
  this.hasImage = this.engine.hasImage();
  this.canUndo = this.engine.canUndo();
  this.canRedo = this.engine.canRedo();
  this.zoomPct = this.engine.getZoomPercent();
  this.adjustBrightness = this.engine.getBrightness();
  this.adjustContrast = this.engine.getContrast();
  this.engine.draw(this.ctx);   // 顺手重绘
}
```

### 7.3 build()：五段式布局

`build()` 自上而下五段（Index.ets:613），每段都是"容器 + 子组件 + 属性链"：

```ets
build() {
  Column() {                                    // 最外层：全屏竖排
    // ── 第 1 段：标题栏 ──────────────────────
    Row({ space: 8 }) {                         // Row = 横排容器，子元素间距 8
      Text('鸿绘').fontSize(18).fontWeight(FontWeight.Bold)
      Blank()                                   // 弹性占位，把后面俩按钮推到最右
      Button('打开')
        .onClick(() => { this.doOpen(); })      // 属性链：点击事件
      SaveButton({ icon: SaveIconStyle.FULL_FILLED,
                   text: SaveDescription.SAVE_IMAGE,
                   buttonType: ButtonType.Capsule })
        .onClick(() => { this.doSave(); })      // 系统安全按钮（保存控件）
    }
    .width('100%').height(52).backgroundColor('#111111')   // 容器自身的属性

    // ── 第 2 段：画布（占据剩余全部空间） ──────────
    Canvas(this.ctx)
      .width('100%')
      .layoutWeight(1)                          // 关键：吃掉剩余空间
      .onReady(() => { this.syncViewport(); })  // 画布就绪 → 初始化引擎视口
      .onTouch((event: TouchEvent) => {         // 触摸 → 整包转发给引擎
        if (this.busy) { return; }
        this.engine.onTouch(event);
        this.zoomPct = this.engine.getZoomPercent();
      })
      .onAreaChange((_oldArea: Area, _newArea: Area) => {   // 尺寸变化（如旋转屏幕）
        this.syncViewport();
      })

    // ── 第 3 段：状态栏（缩放百分比 + 提示文字 + 加载动画） ──
    Row({ space: 8 }) {
      Text(this.zoomPct)
      Text(this.hintMsg).layoutWeight(1).maxLines(1)
      if (this.busy) {                          // build 里允许 if：条件渲染
        LoadingProgress().width(16).height(16)  // 系统自带的小转圈
      }
    }
    .height(26)

    // ── 第 4 段：当前工具的参数面板（if/else 选一个显示） ──
    this.PanelHost()

    // ── 第 5 段：两行可横向滚动的按钮 ────────────
    Scroll() {                                  // 操作条：撤销/重做/旋转/翻转/水印/适应
      Row({ space: 8 }) {
        this.OpButton('撤销', OpCmd.UNDO)
        this.OpButton('重做', OpCmd.REDO)
        // ... 旋转90° / 水平翻转 / 垂直翻转 / 水印 / 适应屏幕
      }
    }
    .scrollable(ScrollDirection.Horizontal).height(42)

    Scroll() {                                  // 工具条：选择/画笔/橡皮/.../裁剪/调节
      Row({ space: 8 }) {
        this.ToolButton('选择', ToolKind.NONE)
        this.ToolButton('画笔', ToolKind.BRUSH)
        // ... 11 个工具按钮
      }
    }
    .scrollable(ScrollDirection.Horizontal).height(52)
  }
  .width('100%').height('100%').backgroundColor('#111111')
}
```

几个 ArkUI 的通用模式都在这段里：

- **`layoutWeight(1)`**：按权重分配剩余空间。画布设 1、其他段落都是固定高度，于是画布自动吃掉所有富余空间——无论屏幕多大多小，布局都成立。这是响应式布局最常用的手段。
- **属性链**：`.width('100%').height(52).backgroundColor('#111111')` 一路点下去，每个点返回组件自身，所以可以无限串。读的时候从上往下就是"样式声明"。
- **事件也是属性**：`.onClick(() => {...})`、`.onTouch(...)` 都是属性链的一环，传入的是一个箭头函数（回调）。
- **`if` 条件渲染**：`busy` 时才出现的小转圈，`busy` 变回 false 自动消失。

### 7.4 @Builder：复用界面积木

七个操作按钮长得一模一样（只是文字和行为不同），用 `@Builder` 封装成"带参数的积木"：

```ets
// entry/src/main/ets/pages/Index.ets:584
@Builder
OpButton(label: string, kind: OpCmd) {
  Button(label)
    .fontSize(12).height(28)
    .backgroundColor(this.opEnabled(kind) ? '#3A3A3A' : '#262626')  // 可用=亮色
    .fontColor(this.opEnabled(kind) ? '#FFFFFF' : '#666666')        // 禁用=暗色
    .enabled(this.opEnabled(kind))                                  // 禁用=不可点
    .onClick(() => { this.runOp(kind); })
}

private opEnabled(kind: OpCmd): boolean {
  if (kind === OpCmd.UNDO) {
    return this.canUndo && !this.busy;      // 撤销：有历史且不忙才可用
  }
  return this.hasImage && !this.busy;       // 其余：有图且不忙
}
```

`ToolButton` 同理。效果：**按钮的可用/禁用状态完全由 `@State` 数据推导**，不需要写任何"刷新按钮"的代码——`canUndo` 一变，七个按钮自动重算颜色。

`PanelHost` 则是根据当前工具切换底部面板的"路由器"：

```ets
@Builder
PanelHost() {
  if (this.uiTool === ToolKind.CROP)        { this.CropPanel(); }
  else if (this.uiTool === ToolKind.ADJUST) { this.AdjustPanel(); }
  else if (this.uiTool === ToolKind.ERASER) { this.EraserPanel(); }
  else if (this.uiTool === ToolKind.TEXT)   { this.TextPanel(); }
  else if (this.uiTool === ToolKind.BRUSH || this.uiTool === ToolKind.LINE
    || this.uiTool === ToolKind.RECT || this.uiTool === ToolKind.CIRCLE
    || this.uiTool === ToolKind.ELLIPSE || this.uiTool === ToolKind.DOT) {
    this.DrawPanel();                        // 六种绘画工具共用一个面板
  }
}
```

### 7.5 @CustomDialog：文字输入弹窗

```ets
// entry/src/main/ets/pages/Index.ets:22
@CustomDialog
struct TextInputDialog {
  controller?: CustomDialogController;       // 弹窗控制器（框架自动注入）
  @State inputText: string = '';
  onConfirm: (text: string) => void = (text: string) => {};   // 回调：确定
  onCancel: () => void = () => {};                            // 回调：取消

  aboutToDisappear(): void {
    this.onCancel();          // 兜底：弹窗以任何方式消失（含点空白处）都算取消
  }

  build() {
    Column({ space: 16 }) {
      Text('添加文字').fontSize(17).fontWeight(FontWeight.Bold)
      TextInput({ placeholder: '请输入文字内容', text: this.inputText })
        .onChange((v: string) => { this.inputText = v; })
      Row({ space: 12 }) {
        Button('取消').onClick(() => {
          this.onCancel();
          this.controller?.close();          // ?. ：controller 不存在就不调用
        })
        Button('确定').onClick(() => {
          const t: string = this.inputText.trim();
          if (t.length > 0) { this.onConfirm(t); }   // 有内容才确认
          else { this.onCancel(); }
          this.controller?.close();
        })
      }
    }
    .padding(20).width('86%')
  }
}
```

`aboutToDisappear` 兜底是一个实战教训的产物：弹窗带 `autoCancel: true`（点弹窗外的空白处自动关闭），这种关闭方式**不经过任何按钮**。如果不兜底，引擎里暂存的文字锚点（`pendingTextPos`，见 6.10 节）就永远不会清掉，用户下次点画布会出现"新点击不弹窗/文字落老位置"的诡异行为。加上这四行后，**无论弹窗怎么消失，取消语义都完整**。

弹窗的创建与回调接线（Index.ets:81）：

```ets
private textDialog: CustomDialogController = new CustomDialogController({
  builder: TextInputDialog({
    onConfirm: (t: string): void => {   // 用户点确定
      this.engine.addText(t);           // → 引擎落字
      this.syncUi();
    },
    onCancel: (): void => {
      this.engine.clearPendingText();   // → 引擎作废锚点
    }
  }),
  autoCancel: true
});
```

### 7.6 打开图片：PhotoViewPicker

```ets
// entry/src/main/ets/pages/Index.ets:194
private async doOpen(): Promise<void> {
  if (this.busy) { return; }
  try {
    // ① 创建系统相册选择器（选图界面完全由系统提供，无需任何权限）
    const picker: photoAccessHelper.PhotoViewPicker = new photoAccessHelper.PhotoViewPicker();
    const opt: photoAccessHelper.PhotoSelectOptions = new photoAccessHelper.PhotoSelectOptions();
    opt.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;  // 只选图片
    opt.maxSelectNumber = 1;                                          // 最多选 1 张
    const res: photoAccessHelper.PhotoSelectResult = await picker.select(opt);  // ② 弹出相册
    if (res.photoUris.length === 0) { return; }                       // 用户取消

    this.busy = true;                        // ③ 进入忙态（锁交互、显示转圈）
    this.hintMsg = '正在加载图片...';
    await this.engine.loadImage(res.photoUris[0]);   // ④ 交给引擎（6.3 节）
    this.syncUi();
  } catch (error) {
    // catch 里必须立刻把 error 转成 BusinessError 类型再取字段
    const err: BusinessError = error as BusinessError;
    this.hintMsg = '图片加载失败';
    this.toast('打开图片失败：' + err.message);
  } finally {
    this.busy = false;                       // ⑤ 无论成败都解除忙态
  }
}
```

`PhotoViewPicker` 是鸿蒙的**安全控件**思路：应用不需要（也拿不到）"读取整个相册"的敏感权限，选图动作本身由系统界面完成，用户选中的那张以临时 `uri` 授权给应用。权限最小化，用户隐私得到保护。

### 7.7 保存：SaveButton 安全控件 + 图库写回

保存按钮用的是系统组件 `SaveButton`（见 7.3 节标题栏代码）。它是另一个安全控件：**用户点击它的瞬间，系统临时授予"往图库写一张图"的权限**，应用全程不需要申请任何常驻权限。

点击后 `doSave`（Index.ets:334）走五步：

```ets
private async doSave(): Promise<void> {
  this.busy = true;
  this.hintMsg = '正在导出图片...';
  try {
    // ① 引擎离屏渲染成品位图（6.16 节）
    const pm: image.PixelMap = await this.engine.renderExportPM();

    // ② 在图库创建一个空白的 JPEG 资产，系统返回它的 uri
    const context = this.getUIContext().getHostContext();
    const helper: photoAccessHelper.PhotoAccessHelper =
        photoAccessHelper.getPhotoAccessHelper(context);
    const uri: string = await helper.createAsset(photoAccessHelper.PhotoType.IMAGE, 'jpeg');

    // ③ 按写模式打开这个 uri，拿到 fd
    const file: fileIo.File = fileIo.openSync(uri, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE);

    // ④ 图片打包器把位图编码成 JPEG（质量 95）直接写进 fd
    const packer: image.ImagePacker = image.createImagePacker();
    try {
      await packer.packToFile(pm, file.fd, { format: 'image/jpeg', quality: 95 });
      this.toast('已保存到图库');
    } finally {
      fileIo.closeSync(file);    // ⑤ 文件和打包器必须释放
      packer.release();
    }
  } catch (error) {
    const err: BusinessError = error as BusinessError;
    this.toast('保存失败：' + err.message);
  } finally {
    this.busy = false;
  }
}
```

值得注意的三个点：

- `getUIContext().getHostContext()`：从界面上下文一路拿到应用上下文，系统服务（如相册助手）都从上下文获取——这是鸿蒙"上下文（Context）"体系的典型用法；
- 嵌套 `try...finally`：内层管 packer 和文件句柄，外层管 busy 状态，各管各的，职责单一；
- 质量 95：JPEG 有损压缩的质量参数，95 在肉眼无损和文件体积之间取平衡。

### 7.8 操作分发：OpCmd 枚举 + runOp

七个操作按钮统一走 `OpCmd` 枚举分发（Index.ets:565）：

```ets
private runOp(kind: OpCmd): void {
  if (kind === OpCmd.UNDO)      { this.doUndo(); }
  else if (kind === OpCmd.REDO) { this.doRedo(); }
  else if (kind === OpCmd.ROTATE)   { this.doRotate(); }
  else if (kind === OpCmd.FLIP_H)   { this.doFlipH(); }
  else if (kind === OpCmd.FLIP_V)   { this.doFlipV(); }
  else if (kind === OpCmd.WATERMARK){ this.doWatermark(); }
  else                              { this.doFit(); }
}
```

其中"重做"按钮的实现体现了它"一键重置"的特殊语义（Index.ets:237）：

```ets
private async doRedo(): Promise<void> {
  if (!this.hasImage || this.busy) { return; }
  this.busy = true;
  if (this.uiTool === ToolKind.CROP) {     // 正在裁剪时按重做：
    this.uiTool = ToolKind.NONE;           // 先自动退出裁剪工具
    this.engine.tool = ToolKind.NONE;
    this.hintMsg = this.hintFor(ToolKind.NONE);
  }
  await this.engine.resetToInitial();      // 真身：一键重置（6.7 节）
  this.busy = false;
  this.syncUi();
}
```

---

## 8. 开发中的真实踩坑与经验

这一章是本项目调试记录的精华。四个真实案例，每一个都是"编译通过、运行出问题"的典型，展示鸿蒙开发中真正的难点在哪。

### 8.1 案例：画布上图片忽大忽小 —— drawImage 的 3 参 vs 5 参

**现象**：同样的代码，预览时图片尺寸正常，真机上却只显示成一小块，比例也不对。

**根因**：vp 单位的画布上，`ctx.drawImage(pm, x, y)`（3 参数版本）不会自动按"图片真实像素 → vp"换算，实际绘制行为与预期不符。

**修复**：始终使用 5 参数版本，显式给出目标宽高（EditorEngine.ets:889）：

```ets
const pmInfo: image.ImageInfo = pm.getImageInfoSync();
ctx.drawImage(pm,
  -r.w / 2 - r.x, -r.h / 2 - r.y,
  pmInfo.size.width, pmInfo.size.height);   // 显式指定绘制宽高
```

**教训**：Canvas 2D 的 API 看起来和 Web 里一模一样，但**单位语义不同**（vp vs px），跨平台经验不能直接照搬。拿不准的 API 行为，先查文档再动手。

### 8.2 案例：水印在屏幕上正常、导出后消失/变形 —— vp/px 双单位

**现象**：屏幕预览水印完好，保存到图库后水印缺失或字号异常。

**根因**：导出用的离屏画布是 px 单位，而水印的字体单位写的是 vp。两个单位在同一段代码里混用，绘制结果自然不一致。

**修复**：`drawOverlay`（屏幕，vp）与 `drawOverlayOff`（导出，px）**成对实现**，字体单位跟着画布走：

```ets
// 屏幕版（EditorEngine.ets:962）
ctx.font = 'bold ' + ov.fontSize + unit + ' sans-serif';   // unit === 'vp'
// 导出版（EditorEngine.ets:1096）
octx.font = 'bold ' + ov.fontSize + 'px sans-serif';
```

**教训**：凡是"同一套绘制逻辑要上两个画布"的场景，第一件事就是确认两个画布的单位，并把单位差异隔离成参数或成对函数。

### 8.3 案例：日志里浮点数打印不出来 —— hilog 不支持 %f

**现象**：`hilog.info(0x0A01, 'HongHui', 'baseScale=%f', this.baseScale)` 打出来是乱码或空白。

**根因**：鸿蒙的 hilog 格式串只支持 `%s`、`%{public}s`、`%{public}d` 等基础占位符，**不支持 C 语言风格的 `%f` 浮点占位符**。

**修复**：浮点数先 `toFixed()` 转字符串，再用 `%s` 输出（EditorEngine.ets:241）：

```ets
hilog.info(HH_DOMAIN, HH_TAG,
  'applyView baseScale=%{public}s vp=%{public}s x %{public}s',
  this.baseScale.toFixed(4), this.vpW.toFixed(2), this.vpH.toFixed(2));
```

**教训**：日志是排查问题唯一的窗口（真机上没有断点），日志本身失效会加倍排障成本。写第一行日志时就要验证输出格式对不对。

### 8.4 案例：文字工具点了没反应 —— 分支死代码

**现象**：文字工具下点击画布，输入框死活不弹；其他工具全部正常。

**排查**：日志显示 `handleUp` 被正常调用，但 `onRequestText` 一次都没触发。通读 `handleUp` 发现问题在**分支顺序**：

```ets
// 修复前的逻辑（示意）：
private handleUp(t: TouchObject): void {
  if (this.panning) {          // ← 文字工具在 handleDown 里把 panning 设成了 true
    this.panning = false;
    return;                    // ← 到这里就返回了，后面的 TEXT 分支永远走不到
  }
  if (this.tool === ToolKind.TEXT) {
    // 弹输入框的代码……成了"死代码"
  }
  ...
}
```

文字工具的手势设计是"单指按住可以平移画面，轻点才弹窗"（见 6.9 节），所以 `handleDown` 里把 `panning` 置了 true；但 `handleUp` 把 `panning` 分支放在了 `TEXT` 分支**前面**，导致每次抬手都在第一个分支被拦截返回，TEXT 分支永远不可达。

**修复**：把 TEXT 分支**提到 panning 分支之前**（EditorEngine.ets:714，即 6.9 节引用的最终版本）。

**教训**（这是本项目最有价值的一条）：**`return` 会屏蔽一切**。在多个 `if...return` 串联的函数里，靠后分支是否可达，取决于前面每个分支的 return 条件与它的交集。改这类函数时，必须画一遍"各工具 × 各分支"的通路表；排查这类问题时，"日志到了哪个函数但没有哪个输出"是最锋利的线索。

### 8.5 案例：疑似"闪退" —— 三步排查法

**现象**：用户反馈应用"闪退"（点一下就退回桌面）。

**实际结论**：**不是崩溃**。按三步排查后确认：进程依然存活、系统故障日志目录（faultlogger）里没有任何记录、hilog 显示当时发生了 RecentDock 切换——是误触导航手势把应用切到了后台，再回来时状态完好。

**三步排查法**（可复用到任何"疑似崩溃"）：

1. `shell ps` 看进程还在不在——在，就基本排除崩溃；
2. 看 faultlogger 目录有无新文件——崩溃必然产生故障日志；
3. 拉 hilog 看退出时间点前后的系统事件——切后台、被系统回收、崩溃，三种"消失"在日志里的特征完全不同。

**教训**：先定性（崩溃/切后台/被回收），再定位。不要一上来就翻代码。

### 8.6 工程经验汇总

| 经验 | 一句话版本 |
| --- | --- |
| 资源必须显式释放 | 位图 `release()`、文件 `closeSync()`、打包器 `release()`，且都放 `finally` |
| 撤销靠快照，快照必须深拷贝 | 浅拷贝共享内部对象，历史会被后续编辑"污染" |
| 一次连续交互只 commit 一次 | 否则撤销粒度稀碎（擦一笔要撤销几十次） |
| 状态即真相 | 位图可由"原图 + 参数"随时重算，撤销/重置的实现难度骤降 |
| 忙态要全局锁 | `busy` 一个变量拦住所有入口，防止重入（连点两次保存） |
| 回调解耦 | 引擎不 import 界面，界面通过回调接收事件——逻辑层可独立测试复用 |
| 日志先行 | 每个关键步骤一条 hilog，出问题时日志就是时间机器 |

---

## 9. 想继续开发，可以做点什么

结合产品规划文档（`plan/鸿绘_调试因果链与未解决节点.md`）里记录的未完成项，以下方向都有清晰的实现切入点：

1. **水印自定义**：把 `addWatermark()` 里写死的文案、透明度、旋转角改成参数，加一个设置面板——数据结构不用动，只改一个方法加一个面板。
2. **形状填充**：`OverlayObject` 加一个 `filled: boolean` 字段，`drawOverlay` 里矩形/圆/椭圆分支按它选择 `fill()` 或 `stroke()`——注意导出版 `drawOverlayOff` 要同步改。
3. **滤镜（黑白/复古/锐化）**：照抄 `applyAdjust` 的骨架（读缓冲 → 逐像素公式 → 写回），只是换公式。
4. **分享**：需求 9 的分享能力可以用系统分享 Kit 实现，思路与保存类似（导出位图 → 交给系统分享面板）。
5. **导出落图核验**：目前水印的导出结果已在模拟器验证；如有条件可在真机上做一轮"导出 → 相册查看 → 放大比对"的人工核验。

至此，从"一个空工程"到"一个可用的图片编辑器"，鸿绘用四个文件走完了鸿蒙应用开发的完整闭环：**配置定义身份 → Ability 创建窗口 → 页面描述界面 → 引擎承载逻辑 → Kit 连接系统能力**。理解了这条主线，再看任何鸿蒙应用的结构都不会陌生。

---

*本文档基于鸿绘 2026-11 版本源码编写。代码行号以当前仓库为准：`EntryAbility.ets`(63 行) / `EditorTypes.ets`(161 行) / `EditorEngine.ets`(1127 行) / `Index.ets`(728 行)。*
