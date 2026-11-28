/**
 * @file EditorTypes.ets
 * @brief 鸿绘图片编辑器的基础数据类型与全局常量定义
 *
 * 本文件是编辑器的公共数据契约层，集中定义了 UI 层（pages/Index.ets）与
 * 引擎层（model/EditorEngine.ets）共享的全部基础类型：
 * - ToolKind      用户可切换的编辑工具枚举
 * - OverlayKind   叠加在图片上的覆盖物类型枚举
 * - Pt / RectD    二维点与矩形的几何基础类
 * - OverlayObject 所有绘制元素（笔迹、图形、文字、水印）的统一数据模型
 * - EditState     一次编辑会话的完整状态快照（撤销 / 重做的基本单元）
 * - 全局常量      默认调色板、历史记录上限、图片尺寸上限
 *
 * 本模块为纯数据定义，不包含任何业务逻辑与 UI 依赖。
 *
 * @author 鸿绘开发团队
 * @date 2026-11-17
 */

/**
 * 编辑工具类型枚举。
 *
 * 表示用户当前在工具栏选中的编辑工具，决定引擎对触摸事件的分发方式：
 * - 浏览类（NONE、ADJUST、TEXT）：单指拖动平移画面；
 * - 绘制类（BRUSH、ERASER、LINE、RECT、CIRCLE、ELLIPSE、DOT）：
 *   在图片上生成覆盖物或擦除已有覆盖物；
 * - 区域类（CROP）：进入裁剪框拖拽模式，此时禁用双指捏合缩放。
 *
 * @example
 * // 将引擎当前工具切换为画笔
 * engine.tool = ToolKind.BRUSH;
 */
export enum ToolKind {
  /** 浏览模式：无激活工具，单指拖动平移画面，双指捏合缩放。 */
  NONE = 0,
  /** 画笔：拖动绘制自由曲线（生成 STROKE 覆盖物）。 */
  BRUSH = 1,
  /** 橡皮：划过覆盖物将其整条擦除（仅作用于覆盖物，不影响原图像素）。 */
  ERASER = 2,
  /** 直线：拖动确定起点与终点，绘制线段（生成 LINE 覆盖物）。 */
  LINE = 3,
  /** 矩形：拖动确定对角线，绘制矩形框（生成 RECT 覆盖物）。 */
  RECT = 4,
  /** 圆形：拖动确定外接矩形的对角线，绘制正圆（生成 CIRCLE 覆盖物）。 */
  CIRCLE = 5,
  /** 椭圆：拖动确定外接矩形的对角线，绘制椭圆（生成 ELLIPSE 覆盖物）。 */
  ELLIPSE = 6,
  /** 圆点：点击画布在触点处生成实心圆点（生成 DOT 覆盖物）。 */
  DOT = 7,
  /** 文字：点击画布位置后由 UI 弹出输入框，确认后生成 TEXT 覆盖物。 */
  TEXT = 8,
  /** 裁剪：显示可拖拽的裁剪框，确认后按框内区域裁剪图片（修改 EditState.imgRect）。 */
  CROP = 9,
  /** 调节：配合亮度 / 对比度滑杆使用，本身不在画布上直接绘制。 */
  ADJUST = 10
}

/**
 * 覆盖物类型枚举。
 *
 * 与 ToolKind 不同，本枚举描述已生成覆盖物的持久化类型，
 * 不包含 NONE、CROP、ADJUST、ERASER 等交互态工具。
 * 取值会写入 EditState.overlays 并随状态快照参与撤销 / 重做。
 */
export enum OverlayKind {
  /** 自由手绘笔迹（由采样点序列构成，绘制时做二次贝塞尔平滑）。 */
  STROKE = 0,
  /** 直线段（起点 (x1, y1) 到终点 (x2, y2)）。 */
  LINE = 1,
  /** 矩形框（由 (x1, y1) 与 (x2, y2) 确定的外接矩形，仅描边不填充）。 */
  RECT = 2,
  /** 正圆（圆心为对角线中点，半径取外接矩形宽高较小值的一半）。 */
  CIRCLE = 3,
  /** 椭圆（以外接矩形的宽高为两轴直径，圆心为对角线中点）。 */
  ELLIPSE = 4,
  /** 实心圆点（位于 (x1, y1)，半径由 strokeWidth 推导，最小 2px）。 */
  DOT = 5,
  /** 单行文字（锚点为 (x1, y1)，字号 fontSize，颜色 color，加粗绘制）。 */
  TEXT = 6,
  /** 平铺水印（以 (x1, y1)-(x2, y2) 为铺贴区域，文本按网格平铺并倾斜 -30°）。 */
  WATERMARK = 7
}

/**
 * 二维点类。
 *
 * 坐标单位取决于所处上下文：屏幕坐标系下为 vp（视图像素），
 * 图像坐标系下为像素（px）。本类仅为数据载体，不包含任何运算方法。
 *
 * @example
 * const p: Pt = new Pt(120, 80);
 */
export class Pt {
  /** 横坐标。 */
  x: number = 0;
  /** 纵坐标。 */
  y: number = 0;

  /**
   * 构造一个二维点。
   *
   * @param x 横坐标
   * @param y 纵坐标
   */
  constructor(x: number, y: number) {
    this.x = x;
    this.y = y;
  }
}

/**
 * 矩形类（左上角 + 宽高表示法）。
 *
 * 约定 x / y 为左上角坐标，w / h 为宽高；
 * 使用前应确保宽高非负（可借助引擎层 normRect 工具函数归一化）。
 *
 * @example
 * const r: RectD = new RectD(10, 20, 300, 200);
 */
export class RectD {
  /** 左上角横坐标。 */
  x: number = 0;
  /** 左上角纵坐标。 */
  y: number = 0;
  /** 宽度。 */
  w: number = 0;
  /** 高度。 */
  h: number = 0;

  /**
   * 构造一个矩形。
   *
   * @param x 左上角横坐标
   * @param y 左上角纵坐标
   * @param w 宽度
   * @param h 高度
   */
  constructor(x: number, y: number, w: number, h: number) {
    this.x = x;
    this.y = y;
    this.w = w;
    this.h = h;
  }
}

/**
 * 覆盖物统一数据模型。
 *
 * 所有叠加在图片上的绘制元素（笔迹、图形、文字、水印）均以本类实例
 * 存放在 EditState.overlays 中，通过 kind 字段区分具体形态，
 * 未使用的字段保持默认值。坐标一律为图像坐标系（px），与屏幕的缩放、
 * 平移、旋转无关，便于导出时按原始尺寸重绘。
 *
 * @example
 * // 创建一个红色实心圆点覆盖物
 * const dot: OverlayObject = new OverlayObject(OverlayKind.DOT, '#FF0000', 6, 1);
 * dot.x1 = 100;
 * dot.y1 = 80;
 */
export class OverlayObject {
  /** 覆盖物类型。 */
  kind: OverlayKind = OverlayKind.STROKE;
  /** 绘制颜色（#RRGGBB 格式字符串）。 */
  color: string = '#FF0000';
  /** 描边宽度（px）；圆点类型时兼作直径依据。 */
  strokeWidth: number = 6;
  /** 整体不透明度，取值范围 [0, 1]。 */
  opacity: number = 1;
  /** 文字内容（仅 TEXT / WATERMARK 类型使用）。 */
  text: string = '';
  /** 文字字号（px，仅 TEXT / WATERMARK 类型使用）。 */
  fontSize: number = 36;
  /** 起点横坐标（图像坐标系）：笔迹不使用、圆点 / 文字为锚点、图形为对角线一端、水印为铺贴区域左上角。 */
  x1: number = 0;
  /** 起点纵坐标（图像坐标系）。 */
  y1: number = 0;
  /** 终点横坐标（图像坐标系）：图形为对角线另一端、水印为铺贴区域右下角。 */
  x2: number = 0;
  /** 终点纵坐标（图像坐标系）。 */
  y2: number = 0;
  /** 笔迹采样点序列（仅 STROKE 类型使用），坐标为图像坐标系。 */
  pts: Pt[] = [];
  /** 文字实测宽度缓存（px）；-1 表示尚未测量，包围盒计算时退化为按字数估算。 */
  measuredWidth: number = -1;
  /** 覆盖物唯一标识（uuid）；协同编辑时用于跨端引用 / 撤销，单机时保持 ''。 */
  id: string = '';
  /** 作者用户标识（协同编辑时记录创建者，单机时保持 ''）。 */
  author: string = '';

  /**
   * 构造覆盖物。
   *
   * 仅初始化所有类型共用的样式字段，其余字段由调用方按需赋值。
   *
   * @param kind        覆盖物类型
   * @param color       绘制颜色（#RRGGBB）
   * @param strokeWidth 描边宽度（px）
   * @param opacity     不透明度 [0, 1]
   */
  constructor(kind: OverlayKind, color: string, strokeWidth: number, opacity: number) {
    this.kind = kind;
    this.color = color;
    this.strokeWidth = strokeWidth;
    this.opacity = opacity;
  }

  /**
   * 深拷贝当前覆盖物。
   *
   * 逐字段复制，其中 pts 数组逐点克隆，确保副本与原件完全独立。
   * 主要供撤销 / 重做历史快照使用（EditState.deepCopy 内部调用）。
   *
   * @returns 与原对象无共享引用的新实例
   */
  deepCopy(): OverlayObject {
    const copy: OverlayObject = new OverlayObject(this.kind, this.color, this.strokeWidth, this.opacity);
    copy.text = this.text;
    copy.fontSize = this.fontSize;
    copy.x1 = this.x1;
    copy.y1 = this.y1;
    copy.x2 = this.x2;
    copy.y2 = this.y2;
    copy.measuredWidth = this.measuredWidth;
    copy.id = this.id;
    copy.author = this.author;
    const ptsCopy: Pt[] = [];
    for (let i: number = 0; i < this.pts.length; i++) {
      ptsCopy.push(new Pt(this.pts[i].x, this.pts[i].y));
    }
    copy.pts = ptsCopy;
    return copy;
  }

  /**
   * 计算覆盖物的轴对齐包围盒（图像坐标系）。
   *
   * 不同类型的计算策略：
   * - STROKE：遍历采样点求最小 / 最大值；
   * - DOT：以锚点为宽高为 0 的退化矩形；
   * - TEXT：优先使用 measuredWidth 实测宽度，
   *   未测量时按「字号 × 0.62 × 字符数」估算，高度按字号、锚点垂直居中推算；
   * - 其余类型：以 (x1, y1) 与 (x2, y2) 为对角求并集矩形。
   *
   * 主要供橡皮擦命中检测（EditorEngine.overlayHit）做快速粗筛。
   *
   * @returns 包围盒矩形（宽高可能为 0）
   */
  bbox(): RectD {
    // 笔迹：遍历采样点求最小包围矩形
    if (this.kind === OverlayKind.STROKE) {
      if (this.pts.length === 0) {
        return new RectD(this.x1, this.y1, 0, 0);
      }
      let minX: number = Number.MAX_VALUE;
      let minY: number = Number.MAX_VALUE;
      let maxX: number = -Number.MAX_VALUE;
      let maxY: number = -Number.MAX_VALUE;
      for (let i: number = 0; i < this.pts.length; i++) {
        const p: Pt = this.pts[i];
        if (p.x < minX) {
          minX = p.x;
        }
        if (p.y < minY) {
          minY = p.y;
        }
        if (p.x > maxX) {
          maxX = p.x;
        }
        if (p.y > maxY) {
          maxY = p.y;
        }
      }
      return new RectD(minX, minY, maxX - minX, maxY - minY);
    }
    // 圆点：锚点退化矩形
    if (this.kind === OverlayKind.DOT) {
      return new RectD(this.x1, this.y1, 0, 0);
    }
    // 文字：优先实测宽度，未测量时按字数估算（0.62 为平均字宽系数）
    if (this.kind === OverlayKind.TEXT) {
      const w: number = this.measuredWidth > 0 ? this.measuredWidth : this.fontSize * 0.62 * this.text.length;
      return new RectD(this.x1, this.y1 - this.fontSize / 2, w, this.fontSize);
    }
    // 直线 / 矩形 / 圆形 / 椭圆 / 水印：对角两点求并集矩形
    const minX: number = Math.min(this.x1, this.x2);
    const minY: number = Math.min(this.y1, this.y2);
    const maxX: number = Math.max(this.x1, this.x2);
    const maxY: number = Math.max(this.y1, this.y2);
    return new RectD(minX, minY, maxX - minX, maxY - minY);
  }
}

/**
 * 编辑状态快照类。
 *
 * 完整描述某一时刻的编辑结果，是撤销 / 重做历史栈的基本单元。
 * 引擎每次提交修改（commit）前都会将当前状态深拷贝压入历史栈。
 *
 * @example
 * const snapshot: EditState = engine.state.deepCopy();
 */
export class EditState {
  /** 当前图片的有效显示区域（图像坐标系，px）：x / y 为区域在原图中的偏移，w / h 为区域尺寸；执行裁剪会修改本字段。 */
  imgRect: RectD = new RectD(0, 0, 0, 0);
  /** 累计旋转角度（度），有效取值 0 / 90 / 180 / 270。 */
  rotation: number = 0;
  /** 是否水平翻转。 */
  flipH: boolean = false;
  /** 是否垂直翻转。 */
  flipV: boolean = false;
  /** 亮度调节值，范围 [-100, 100]，0 表示不调节。 */
  brightness: number = 0;
  /** 对比度调节值，范围 [-100, 100]，0 表示不调节。 */
  contrast: number = 0;
  /** 已提交的覆盖物列表（正在绘制中的活动覆盖物不在此列）。 */
  overlays: OverlayObject[] = [];

  /**
   * 深拷贝当前状态。
   *
   * 逐字段复制，其中 imgRect 重新构造、overlays 逐项深拷贝，
   * 确保快照与当前状态完全独立，供历史栈安全保存。
   *
   * @returns 与原状态无共享引用的新实例
   */
  deepCopy(): EditState {
    const s: EditState = new EditState();
    s.imgRect = new RectD(this.imgRect.x, this.imgRect.y, this.imgRect.w, this.imgRect.h);
    s.rotation = this.rotation;
    s.flipH = this.flipH;
    s.flipV = this.flipV;
    s.brightness = this.brightness;
    s.contrast = this.contrast;
    const list: OverlayObject[] = [];
    for (let i: number = 0; i < this.overlays.length; i++) {
      list.push(this.overlays[i].deepCopy());
    }
    s.overlays = list;
    return s;
  }
}

/** 默认调色板：画笔 / 图形工具色板与文字颜色共用的 10 色集合（#RRGGBB 格式）。 */
export const COLOR_PALETTE: string[] = [
  '#FFFFFF', '#000000', '#FF4D4F', '#FF7A45', '#FFD666',
  '#52C41A', '#13C2C2', '#1677FF', '#722ED1', '#EB2F96'
];

/** 撤销历史栈容量上限（步）；超出后丢弃最早的历史记录。 */
export const MAX_HISTORY: number = 40;

/** 加载图片时的最长边像素上限；超过则等比缩小目标尺寸后解码，以控制内存占用。 */
export const IMAGE_SIZE_CAP: number = 4096;
