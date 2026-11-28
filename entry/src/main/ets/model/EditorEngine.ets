/**
 * @file EditorEngine.ets
 * @brief 鸿绘图片编辑器核心引擎
 *
 * EditorEngine 是与 UI 解耦的图片编辑核心，职责包括：
 * 1. 图片加载：从图库 URI 解码像素图（原始图 + 工作图双份）；
 * 2. 视图变换：适配视口、缩放、平移、旋转、翻转及屏幕 / 图像坐标映射；
 * 3. 编辑操作：画笔、橡皮、直线、矩形、圆形、椭圆、圆点、文字、水印、
 *    裁剪、亮度 / 对比度调节；
 * 4. 历史管理：基于状态快照（EditState）的撤销 / 重做，上限 MAX_HISTORY 步；
 * 5. 手势处理：单指绘制 / 平移、双指捏合缩放与双指拖移；
 * 6. 渲染输出：屏幕 Canvas 绘制与离屏画布（OffscreenCanvas）导出；
 * 7. 协同编辑：本机操作外发（onOp）、远端操作应用（applyRemoteOp）、
 *    远端光标 / 草稿 / 输入状态渲染。
 *
 * 引擎通过回调与宿主 UI 通信：
 * - onDirty：状态变化后请求宿主重绘画布；
 * - onRequestText：文字工具点击画布后请求宿主弹出文字输入对话框；
 * - onOp：协同模式下本机产生编辑操作，宿主应经会话广播；
 * - onPresenceOut：协同模式下本机瞬态在线状态（光标 / 草稿），宿主应节流广播。
 *
 * @author 鸿绘开发团队
 * @date 2026-11-17
 */

import { image } from '@kit.ImageKit';
import { LengthMetricsUnit } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { EditState, OverlayKind, OverlayObject, Pt, RectD, ToolKind, IMAGE_SIZE_CAP, MAX_HISTORY } from './EditorTypes';
import {
  AddOpPayload, EditOp, EraseOpPayload, GlobalOpPayload, OpKind, PresencePayload, RemotePresence,
  UndoOpPayload, addPlFromJson, erasePlFromJson, globalPlFromJson, memberColor, opFromJson, opToJson,
  overlayFromJson, overlayToJson, splitIds, undoPlFromJson
} from '../collab/CollabTypes';

/** hilog 日志 domain。 */
const HH_DOMAIN: number = 0x0A01;
/** hilog 日志 tag。 */
const HH_TAG: string = 'HongHui';
/** 用户缩放倍率下限（zoom 变量钳制值）。 */
const MIN_ZOOM: number = 0.2;
/** 用户缩放倍率上限（zoom 变量钳制值）。 */
const MAX_ZOOM: number = 12;

/**
 * 计算两点的欧氏距离。
 *
 * @param a 点 a
 * @param b 点 b
 * @returns 两点间距离
 */
function ptDist(a: Pt, b: Pt): number {
  const dx: number = a.x - b.x;
  const dy: number = a.y - b.y;
  return Math.sqrt(dx * dx + dy * dy);
}

/**
 * 计算点到线段的最短距离。
 *
 * 算法：将点投影到线段所在直线上，把投影参数 t 钳制到 [0, 1]
 * 得到线段上的最近点，再计算两点距离；
 * 线段退化为点（长度平方接近 0）时直接返回点到端点的距离。
 *
 * @param px 点横坐标
 * @param py 点纵坐标
 * @param ax 线段起点横坐标
 * @param ay 线段起点纵坐标
 * @param bx 线段终点横坐标
 * @param by 线段终点纵坐标
 * @returns 点到线段的最短距离
 */
function pointSegDist(px: number, py: number, ax: number, ay: number, bx: number, by: number): number {
  const dx: number = bx - ax;
  const dy: number = by - ay;
  const len2: number = dx * dx + dy * dy;
  // 线段退化：两端点几乎重合，按点到点距离处理
  if (len2 < 1e-9) {
    const ex: number = px - ax;
    const ey: number = py - ay;
    return Math.sqrt(ex * ex + ey * ey);
  }
  // 投影参数 t：钳制到 [0, 1] 使最近点落在线段上
  let t: number = ((px - ax) * dx + (py - ay) * dy) / len2;
  if (t < 0) {
    t = 0;
  } else if (t > 1) {
    t = 1;
  }
  // 线段上离目标点最近的点 (qx, qy)
  const qx: number = ax + t * dx;
  const qy: number = ay + t * dy;
  const ex: number = px - qx;
  const ey: number = py - qy;
  return Math.sqrt(ex * ex + ey * ey);
}

/**
 * 将对角线两点归一化为左上角 + 宽高表示的矩形。
 *
 * 允许两个角点以任意顺序（包括反向拖拽）传入。
 *
 * @param x1 角点 1 横坐标
 * @param y1 角点 1 纵坐标
 * @param x2 角点 2 横坐标
 * @param y2 角点 2 纵坐标
 * @returns 归一化后的矩形
 */
function normRect(x1: number, y1: number, x2: number, y2: number): RectD {
  return new RectD(Math.min(x1, x2), Math.min(y1, y2), Math.abs(x2 - x1), Math.abs(y2 - y1));
}

/**
 * 图片编辑器引擎。
 *
 * 引擎持有当前编辑状态（EditState）与两份像素图：
 * - originalPM：未经调节的原始解码图，作为亮度 / 对比度处理的像素来源；
 * - workPM：应用调节后的工作图，用于屏幕绘制与导出。
 *
 * 宿主接入约定：
 * 1. 初始化时设置 onDirty / onRequestText 回调；
 * 2. 每次回调触发后调用 draw(ctx) 将当前状态渲染到画布；
 * 3. 画布尺寸变化时调用 setViewport(w, h)；
 * 4. 画布的触摸事件透传给 onTouch(event)。
 *
 * @example
 * const engine: EditorEngine = new EditorEngine();
 * engine.onDirty = (): void => { engine.draw(ctx); };
 * await engine.loadImage('file://media/Photo/1'); // 打开图片
 * engine.tool = ToolKind.BRUSH;                   // 切换为画笔
 */
export class EditorEngine {
  /** 原始像素图：未经亮度 / 对比度处理的解码原图，作为调节处理的像素来源。 */
  private originalPM: image.PixelMap | undefined = undefined;
  /** 工作像素图：应用当前亮度 / 对比度后的图，用于屏幕绘制与导出。 */
  private workPM: image.PixelMap | undefined = undefined;
  /** 最近一次已写入工作图的亮度值（配合 ensureAdjust 避免重复像素处理）。 */
  private appliedB: number = 0;
  /** 最近一次已写入工作图的对比度值。 */
  private appliedC: number = 0;

  /** 当前编辑状态（所有编辑操作的直接作用对象）。 */
  private state: EditState = new EditState();
  /** 撤销历史栈（栈顶为最近一次提交前的状态快照）。 */
  private history: EditState[] = [];
  /** 重做栈：执行撤销后暂存被撤销的状态；发生新提交时清空。 */
  private future: EditState[] = [];

  /** 视口宽度（vp，页面画布坐标）。 */
  private vpW: number = 0;
  /** 视口高度（vp）。 */
  private vpH: number = 0;
  /** 基础适配缩放比：图片完整放入视口所需的最小缩放。 */
  private baseScale: number = 1;
  /** 用户缩放因子（双指捏合），最终显示缩放 = baseScale × zoom。 */
  private zoom: number = 1;
  /** 水平平移偏移（vp，正值向右）。 */
  private panX: number = 0;
  /** 垂直平移偏移（vp，正值向下）。 */
  private panY: number = 0;

  /** 活跃触摸点表：key 为触摸点 id，value 为最新屏幕坐标。 */
  private pointers: Map<number, Pt> = new Map();
  /** 双指捏合手势是否进行中。 */
  private pinchActive: boolean = false;
  /** 捏合结束后的「残留手指」锁：所有手指抬起前屏蔽单指操作，防止松开一指时误绘制。 */
  private pinchLatch: boolean = false;
  /** 捏合手势开始时的两指间距。 */
  private pinchD0: number = 1;
  /** 捏合手势开始时的两指中点。 */
  private pinchMid0: Pt = new Pt(0, 0);
  /** 捏合手势开始时的缩放因子。 */
  private pinchZoom0: number = 1;
  /** 捏合手势开始时的水平平移。 */
  private pinchPanX0: number = 0;
  /** 捏合手势开始时的垂直平移。 */
  private pinchPanY0: number = 0;

  /** 本次拖拽起点（屏幕坐标）。 */
  private dragStart: Pt = new Pt(0, 0);
  /** 拖拽过程中最近一次位置（屏幕坐标），用于位移量判定。 */
  private dragLast: Pt = new Pt(0, 0);
  /** 按下后是否发生过位移（区分点击与拖动）。 */
  private dragMoved: boolean = false;
  /** 画面平移是否进行中（浏览类工具的单指拖动）。 */
  private panning: boolean = false;
  /** 平移开始时的 panX 快照（配合 dragStart 计算平移量）。 */
  private panStartX: number = 0;
  /** 平移开始时的 panY 快照。 */
  private panStartY: number = 0;
  /** 画笔最近一次采样位置（屏幕坐标），用于采样间距判定。 */
  private lastSampleScreen: Pt = new Pt(0, 0);

  /** 正在绘制中的覆盖物（尚未提交到 state.overlays）。 */
  private activeOverlay: OverlayObject | undefined = undefined;
  /** 本次橡皮擦除手势是否已提交过历史（一次手势只入栈一次）。 */
  private eraseCommitted: boolean = false;
  /** 橡皮最近位置（屏幕坐标），用于绘制圆形擦除光标；undefined 表示不在擦除状态。 */
  private lastErasePos: Pt | undefined = undefined;

  /** 裁剪框（屏幕坐标，vp）。 */
  private cropRect: RectD = new RectD(0, 0, 0, 0);
  /** 裁剪拖拽模式：0 无拖拽 / 1 整体移动 / 2-5 四个角点 / 6 框外新建框。 */
  private cropDragMode: number = 0;
  /** 裁剪拖拽开始时的裁剪框快照。 */
  private cropStartRect: RectD = new RectD(0, 0, 0, 0);

  /** 离屏导出渲染上下文设置（开启抗锯齿）。 */
  private exportSettings: RenderingContextSettings = new RenderingContextSettings(true);

  // ---------------- 对宿主开放的配置项 ----------------

  /** 当前编辑工具，由 UI 层设置。 */
  tool: ToolKind = ToolKind.NONE;
  /** 绘制颜色（#RRGGBB）。 */
  styleColor: string = '#FF4D4F';
  /** 描边宽度（px）。 */
  styleWidth: number = 6;
  /** 绘制不透明度 [0, 1]。 */
  styleOpacity: number = 1;
  /** 橡皮半径（vp，屏幕单位）。 */
  eraserRadius: number = 24;
  /** 文字字号（px）。 */
  textSize: number = 36;
  /** 文字工具待输入位置（图像坐标）；undefined 表示当前无待输入文字。 */
  pendingTextPos: Pt | undefined = undefined;

  // ---------------- 对宿主开放的回调 ----------------

  /** 脏回调：状态变化后触发，宿主应在回调中调用 draw 重绘画布。 */
  onDirty: () => void = () => {};
  /** 请求文字输入回调：文字工具点击画布后触发，宿主应弹出文字输入对话框。 */
  onRequestText: () => void = () => {};

  // ---------------- 协同编辑（多人实时协作） ----------------

  /** 是否处于协同模式（false 时全部走单机快照历史路径，行为与旧版一致）。 */
  private collabMode: boolean = false;
  /** 协同模式下本机是否为房主（房主操作立即生效；成员全局类操作待广播回包生效）。 */
  private collabIsHost: boolean = false;
  /** 本机用户标识（会话启动时生成）。 */
  private collabUserId: string = '';
  /** 本机昵称。 */
  private collabUserName: string = '';
  /** 本机已提交且未被撤销的操作（协同撤销依据；重置后清空）。 */
  private myOps: EditOp[] = [];
  /** 远端成员在线状态表：key 为 userId，value 为最新光标 / 草稿 / 输入状态。 */
  private remoteUsers: Map<string, RemotePresence> = new Map();
  /** 本次擦除手势累计删除的覆盖物（协同模式下用于构造 ERASE_OVERLAYS 操作）。 */
  private eraseRemoved: OverlayObject[] = [];

  // ---------------- 协同对宿主开放的回调 ----------------

  /** 本机产生协同操作：宿主应把操作提交到协同会话（房主广播 / 成员发房主）。 */
  onOp: (op: EditOp) => void = (op: EditOp) => {};
  /** 本机瞬态在线状态外发（光标 / 草稿 / 输入中）：宿主应经会话节流广播。 */
  onPresenceOut: (p: PresencePayload) => void = (p: PresencePayload) => {};

  /**
   * 是否已加载图片。
   *
   * @returns 已加载工作像素图时返回 true
   */
  hasImage(): boolean {
    return this.workPM !== undefined;
  }

  /**
   * 是否可撤销。
   *
   * 协同模式下依据本机已提交未撤销的操作数判定；
   * 单机模式下依据快照历史栈判定。
   *
   * @returns 可撤销时返回 true
   */
  canUndo(): boolean {
    if (this.collabMode) {
      return this.myOps.length > 0;
    }
    return this.history.length > 0;
  }

  /**
   * 是否可重做。
   *
   * @returns 重做栈非空时返回 true
   */
  canRedo(): boolean {
    return this.future.length > 0;
  }

  /**
   * 获取当前缩放百分比文本。
   *
   * @returns 形如 "100%" 的字符串
   */
  getZoomPercent(): string {
    return Math.round(this.zoom * 100) + '%';
  }

  /**
   * 获取当前状态中的亮度调节值。
   *
   * @returns 亮度值 [-100, 100]
   */
  getBrightness(): number {
    return this.state.brightness;
  }

  /**
   * 获取当前状态中的对比度调节值。
   *
   * @returns 对比度值 [-100, 100]
   */
  getContrast(): number {
    return this.state.contrast;
  }

  /**
   * 加载图库图片并重置全部编辑状态。
   *
   * 以只读方式打开 URI 对应的媒体文件，创建图片源后
   * 交给 decodeAndInstall 完成解码与整体换装。
   *
   * @param uri 图库选择器返回的图片 URI（file://media/... 形式）
   * @throws BusinessError 文件打开、解码失败或图片尺寸无效时抛出
   */
  async loadImage(uri: string): Promise<void> {
    hilog.info(HH_DOMAIN, HH_TAG, 'loadImage start, uri=%{public}s', uri);
    const file: fileIo.File = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
    hilog.info(HH_DOMAIN, HH_TAG, 'openSync ok, fd=%{public}d', file.fd);
    let src: image.ImageSource | undefined = undefined;
    try {
      src = image.createImageSource(file.fd);
      hilog.info(HH_DOMAIN, HH_TAG, 'createImageSource(fd) ok');
      await this.decodeAndInstall(src);
    } finally {
      // 无论成败都释放图片源与文件句柄
      if (src !== undefined) {
        await src.release();
      }
      fileIo.closeSync(file);
    }
  }

  /**
   * 从图片源解码两份像素图并整体换装（图库加载 / 协同底图同步共用）。
   *
   * 处理流程：
   * 1. 读取图片信息，任一边超过 IMAGE_SIZE_CAP 时等比缩小目标解码尺寸；
   * 2. 以相同参数解码两份像素图：originalPM（调节源）与 workPM（显示 / 导出）；
   * 3. 释放旧的像素图，重置状态、历史栈与视图变换，最后请求重绘。
   *
   * @param src 已就绪的图片源（调用方负责释放）
   * @throws BusinessError 解码失败或图片尺寸无效时抛出
   */
  private async decodeAndInstall(src: image.ImageSource): Promise<void> {
    const info: image.ImageInfo = await src.getImageInfo();
    hilog.info(HH_DOMAIN, HH_TAG, 'getImageInfo ok, w=%{public}d, h=%{public}d', info.size.width, info.size.height);
    let dw: number = info.size.width;
    let dh: number = info.size.height;
    if (dw <= 0 || dh <= 0) {
      throw new Error('图片尺寸无效');
    }
    // 超大图：按最长边等比缩小解码尺寸，控制内存占用
    if (dw > IMAGE_SIZE_CAP || dh > IMAGE_SIZE_CAP) {
      const ratio: number = Math.min(IMAGE_SIZE_CAP / dw, IMAGE_SIZE_CAP / dh);
      dw = Math.round(dw * ratio);
      dh = Math.round(dh * ratio);
      hilog.info(HH_DOMAIN, HH_TAG, 'downscale to %{public}d x %{public}d', dw, dh);
    }
    const opts: image.DecodingOptions = {
      editable: true,
      desiredSize: { width: dw, height: dh }
    };
    // 解码两份：A 作为调节源（originalPM），B 作为显示 / 导出用工作图（workPM）
    const pmA: image.PixelMap = await src.createPixelMap(opts);
    hilog.info(HH_DOMAIN, HH_TAG, 'decode A ok');
    const pmB: image.PixelMap = await src.createPixelMap(opts);
    hilog.info(HH_DOMAIN, HH_TAG, 'decode B ok');
    const realInfo: image.ImageInfo = pmA.getImageInfoSync();
    const oldO: image.PixelMap | undefined = this.originalPM;
    const oldW: image.PixelMap | undefined = this.workPM;
    this.originalPM = pmA;
    this.workPM = pmB;
    // 释放上一张图片占用的像素图资源
    if (oldO !== undefined) {
      oldO.release();
    }
    if (oldW !== undefined) {
      oldW.release();
    }
    // 重置编辑状态与历史栈
    this.state = new EditState();
    this.state.imgRect = new RectD(0, 0, realInfo.size.width, realInfo.size.height);
    this.appliedB = 0;
    this.appliedC = 0;
    this.history = [];
    this.future = [];
    this.activeOverlay = undefined;
    this.pendingTextPos = undefined;
    this.lastErasePos = undefined;
    this.zoom = 1;
    this.panX = 0;
    this.panY = 0;
    this.applyView();
    this.markDirty();
    hilog.info(HH_DOMAIN, HH_TAG, 'loadImage done, img=%{public}d x %{public}d',
      realInfo.size.width, realInfo.size.height);
  }

  /**
   * 是否已加载底图。
   *
   * @returns 已加载返回 true
   */
  hasBaseImage(): boolean {
    return this.originalPM !== undefined;
  }

  /**
   * 导出原始底图为 JPEG 字节缓冲（协同底图同步用）。
   *
   * 只打包 originalPM（未经调节的原图）；调节 / 旋转 / 裁剪等
   * 属于引擎状态，由各端操作重放保持一致，无需随图传输。
   *
   * @returns JPEG 编码的字节缓冲
   * @throws Error 未加载图片或打包失败时抛出
   */
  async exportBaseJpeg(): Promise<ArrayBuffer> {
    const pm: image.PixelMap | undefined = this.originalPM;
    if (pm === undefined) {
      throw new Error('未加载图片');
    }
    const packer: image.ImagePacker = image.createImagePacker();
    try {
      const data: ArrayBuffer = await packer.packToData(pm, { format: 'image/jpeg', quality: 85 });
      return data;
    } finally {
      packer.release();
    }
  }

  /**
   * 从内存字节缓冲加载底图并重置全部编辑状态（协同底图同步用）。
   *
   * 语义与 loadImage 一致（全量重置），仅数据来源不同。
   *
   * @param buf 图片字节缓冲（JPEG / PNG 等已编码数据）
   * @throws BusinessError 解码失败或图片尺寸无效时抛出
   */
  async loadImageFromBuffer(buf: ArrayBuffer): Promise<void> {
    hilog.info(HH_DOMAIN, HH_TAG, 'loadImageFromBuffer start, bytes=%{public}d', buf.byteLength);
    const src: image.ImageSource = image.createImageSource(buf);
    try {
      await this.decodeAndInstall(src);
    } finally {
      await src.release();
    }
  }

  /**
   * 设置视口尺寸（画布实际显示区域）。
   *
   * 尺寸变化超过 0.5vp 时重新计算适配缩放并请求重绘；
   * 传入非正数时忽略，避免无效计算。
   *
   * @param w 视口宽度（vp）
   * @param h 视口高度（vp）
   */
  setViewport(w: number, h: number): void {
    if (w <= 0 || h <= 0) {
      return;
    }
    const changed: boolean = Math.abs(w - this.vpW) > 0.5 || Math.abs(h - this.vpH) > 0.5;
    this.vpW = w;
    this.vpH = h;
    if (changed) {
      this.applyView();
      this.markDirty();
    }
  }

  /**
   * 归一化累计旋转角至 [0, 360)。
   *
   * @returns 归一化后的角度（度）
   */
  private normRot(): number {
    let r: number = this.state.rotation % 360;
    if (r < 0) {
      r += 360;
    }
    return r;
  }

  /** 水平翻转符号因子：翻转时为 -1，否则为 1。 */
  private fx(): number {
    return this.state.flipH ? -1 : 1;
  }

  /** 垂直翻转符号因子：翻转时为 -1，否则为 1。 */
  private fy(): number {
    return this.state.flipV ? -1 : 1;
  }

  /**
   * 计算最终显示缩放比。
   *
   * @returns baseScale × zoom
   */
  private scale(): number {
    return this.baseScale * this.zoom;
  }

  /**
   * 图片显示区域中心的横坐标（图像坐标系）。
   *
   * @returns 中心横坐标
   */
  private imgCenterX(): number {
    return this.state.imgRect.x + this.state.imgRect.w / 2;
  }

  /**
   * 图片显示区域中心的纵坐标（图像坐标系）。
   *
   * @returns 中心纵坐标
   */
  private imgCenterY(): number {
    return this.state.imgRect.y + this.state.imgRect.h / 2;
  }

  /**
   * 重新计算视图：将图片完整适配进当前视口。
   *
   * 旋转角为 90° 奇数倍时交换宽高后参与计算，
   * 取横向与纵向适配比例的较小值作为 baseScale，
   * 并重置用户缩放与平移。
   */
  private applyView(): void {
    if (this.vpW <= 0 || this.vpH <= 0) {
      return;
    }
    // 旋转 90° / 270° 时显示宽高与图像宽高互换
    const swap: boolean = this.normRot() % 180 !== 0;
    const w: number = swap ? this.state.imgRect.h : this.state.imgRect.w;
    const h: number = swap ? this.state.imgRect.w : this.state.imgRect.h;
    if (w <= 0 || h <= 0) {
      return;
    }
    // 取较小比例保证图片完整可见（contain 适配）
    this.baseScale = Math.min(this.vpW / w, this.vpH / h);
    this.zoom = 1;
    this.panX = 0;
    this.panY = 0;
    hilog.info(HH_DOMAIN, HH_TAG, 'applyView baseScale=%{public}s vp=%{public}s x %{public}s disp=%{public}s x %{public}s',
      this.baseScale.toFixed(4), this.vpW.toFixed(2), this.vpH.toFixed(2),
      w.toFixed(1), h.toFixed(1));
  }

  /**
   * 适应屏幕：重置视图变换（baseScale 重算、zoom / pan 归位）并重绘。
   */
  fitView(): void {
    this.applyView();
    this.markDirty();
  }

  /**
   * 屏幕坐标 → 图像坐标。
   *
   * 逆变换顺序与 draw() 的正向变换互逆：
   * 去平移与视口居中偏移 → 去翻转 → 去旋转 → 去缩放 → 加图像中心偏移。
   *
   * @param sx 屏幕横坐标（vp）
   * @param sy 屏幕纵坐标（vp）
   * @returns 图像坐标系下的点（px）
   */
  screenToImage(sx: number, sy: number): Pt {
    const rad: number = this.normRot() * Math.PI / 180;
    const cosR: number = Math.cos(rad);
    const sinR: number = Math.sin(rad);
    // 1. 去掉视口居中与用户平移
    const dx: number = sx - this.vpW / 2 - this.panX;
    const dy: number = sy - this.vpH / 2 - this.panY;
    // 2. 去掉水平 / 垂直翻转
    const ux: number = dx / this.fx();
    const uy: number = dy / this.fy();
    // 3. 反向旋转（旋转矩阵转置）
    const rx: number = ux * cosR + uy * sinR;
    const ry: number = -ux * sinR + uy * cosR;
    // 4. 去缩放并补回图像中心偏移，得到图像绝对坐标
    const s: number = this.scale();
    return new Pt(rx / s + this.imgCenterX(), ry / s + this.imgCenterY());
  }

  /**
   * 图像坐标 → 屏幕坐标。
   *
   * 正向变换顺序：减图像中心 → 缩放 → 旋转 → 翻转 → 加视口居中与用户平移。
   *
   * @param p 图像坐标点（px）
   * @returns 屏幕坐标点（vp）
   */
  imageToScreen(p: Pt): Pt {
    const rad: number = this.normRot() * Math.PI / 180;
    const cosR: number = Math.cos(rad);
    const sinR: number = Math.sin(rad);
    const s: number = this.scale();
    // 1. 以图像中心为原点并缩放
    const dx: number = (p.x - this.imgCenterX()) * s;
    const dy: number = (p.y - this.imgCenterY()) * s;
    // 2. 正向旋转
    const rx: number = dx * cosR - dy * sinR;
    const ry: number = dx * sinR + dy * cosR;
    // 3. 翻转后补回视口居中与用户平移
    return new Pt(rx * this.fx() + this.vpW / 2 + this.panX, ry * this.fy() + this.vpH / 2 + this.panY);
  }

  /**
   * 计算图片当前在屏幕上的轴对齐包围盒。
   *
   * 通过 imgRect 对角两点的屏幕投影求并集矩形，
   * 主要用于裁剪框的边界钳制。
   *
   * @returns 图片的屏幕包围盒（vp）
   */
  private imageScreenBounds(): RectD {
    const r: RectD = this.state.imgRect;
    const p1: Pt = this.imageToScreen(new Pt(r.x, r.y));
    const p2: Pt = this.imageToScreen(new Pt(r.x + r.w, r.y + r.h));
    return new RectD(Math.min(p1.x, p2.x), Math.min(p1.y, p2.y), Math.abs(p2.x - p1.x), Math.abs(p2.y - p1.y));
  }

  /**
   * 触发脏回调，请求宿主重绘画布。
   */
  private markDirty(): void {
    this.onDirty();
  }

  /**
   * 提交一次编辑：将当前状态快照压入撤销栈。
   *
   * 超过 MAX_HISTORY 步时丢弃最早的历史记录；
   * 任何新提交都会清空重做栈（线性历史模型）。
   */
  private commit(): void {
    this.history.push(this.state.deepCopy());
    if (this.history.length > MAX_HISTORY) {
      this.history.shift();
    }
    this.future = [];
  }

  /**
   * 撤销：弹出撤销栈顶快照并恢复。
   *
   * 协同模式下改走操作式撤销（collabUndo）：
   * 仅撤销本机已提交的操作（UNDO_MINE），不回退他人编辑。
   *
   * 当前状态被压入重做栈；恢复后按需补做亮度 / 对比度像素处理。
   */
  async undo(): Promise<void> {
    if (this.collabMode) {
      await this.collabUndo();
      return;
    }
    if (this.history.length === 0) {
      return;
    }
    const st: EditState | undefined = this.history.pop();
    if (st === undefined) {
      return;
    }
    this.future.push(this.state.deepCopy());
    this.restoreState(st);
    await this.ensureAdjust();
    this.markDirty();
  }

  /**
   * 重做：弹出重做栈顶快照并恢复。
   *
   * 协同模式下不支持重做（线性操作历史，撤销即时广播）。
   *
   * 当前状态被压回撤销栈；恢复后按需补做亮度 / 对比度像素处理。
   */
  async redo(): Promise<void> {
    if (this.collabMode) {
      return;
    }
    if (this.future.length === 0) {
      return;
    }
    const st: EditState | undefined = this.future.pop();
    if (st === undefined) {
      return;
    }
    this.history.push(this.state.deepCopy());
    this.restoreState(st);
    await this.ensureAdjust();
    this.markDirty();
  }

  /**
   * 恢复图片至加载时的初始状态（清空全部编辑与历史外的临时态）。
   *
   * 单机：提交历史后重建初始状态。
   * 协同：广播 SET_GLOBAL(isReset) 重置操作；房主立即生效，成员待广播回包生效。
   * 重置不参与协同撤销（不进入 myOps）。
   */
  async resetToInitial(): Promise<void> {
    const pm: image.PixelMap | undefined = this.workPM;
    if (pm === undefined) {
      return;
    }
    if (this.collabMode) {
      const pl: GlobalOpPayload = new GlobalOpPayload();
      pl.isReset = true;
      if (this.collabIsHost) {
        this.doResetMutation();
        await this.ensureAdjust();
        this.markDirty();
      }
      this.sendOp(OpKind.SET_GLOBAL, JSON.stringify(pl));
      return;
    }
    this.commit();
    this.doResetMutation();
    await this.ensureAdjust();
    this.markDirty();
  }

  /**
   * 重置的纯状态变更部分：按工作像素图实际尺寸重建初始状态。
   *
   * 单机 resetToInitial 与协同远端重置操作（SET_GLOBAL.isReset）共用；
   * 同时清空本机可撤销操作列表（重置后不可再撤销历史编辑）。
   */
  private doResetMutation(): void {
    const pm: image.PixelMap | undefined = this.workPM;
    if (pm === undefined) {
      return;
    }
    const info: image.ImageInfo = pm.getImageInfoSync();
    const st: EditState = new EditState();
    st.imgRect = new RectD(0, 0, info.size.width, info.size.height);
    this.state = st;
    this.activeOverlay = undefined;
    this.pendingTextPos = undefined;
    this.lastErasePos = undefined;
    this.cropDragMode = 0;
    this.myOps = [];
    this.applyView();
    hilog.info(HH_DOMAIN, HH_TAG, 'reset mutation done, img=%{public}d x %{public}d',
      info.size.width, info.size.height);
  }

  /**
   * 恢复到指定历史状态（撤销 / 重做的内部实现）。
   *
   * 图片区域尺寸或旋转角发生变化时重新适配视图，
   * 避免恢复后图片超出或偏离视口。
   *
   * @param st 要恢复的状态快照
   */
  private restoreState(st: EditState): void {
    const dimsChanged: boolean = st.imgRect.x !== this.state.imgRect.x || st.imgRect.y !== this.state.imgRect.y ||
      st.imgRect.w !== this.state.imgRect.w || st.imgRect.h !== this.state.imgRect.h ||
      st.rotation !== this.state.rotation;
    this.state = st;
    this.activeOverlay = undefined;
    if (dimsChanged) {
      this.applyView();
    }
  }

  /**
   * 顺时针旋转 90°。
   *
   * 单机：提交历史并累加旋转角（模 360）。
   * 协同：广播 SET_GLOBAL 变换操作（携带变更前快照供撤销）；房主立即生效。
   */
  rotate90(): void {
    if (!this.hasImage()) {
      return;
    }
    if (this.collabMode) {
      const pl: GlobalOpPayload = new GlobalOpPayload();
      pl.hasTransform = true;
      pl.rotation = (this.state.rotation + 90) % 360;
      pl.flipH = this.state.flipH;
      pl.flipV = this.state.flipV;
      pl.prevValid = true;
      pl.prevRotation = this.state.rotation;
      pl.prevFlipH = this.state.flipH;
      pl.prevFlipV = this.state.flipV;
      if (this.collabIsHost) {
        this.state.rotation = pl.rotation;
        this.applyView();
        this.markDirty();
      }
      this.sendOp(OpKind.SET_GLOBAL, JSON.stringify(pl));
      return;
    }
    this.commit();
    this.state.rotation = (this.state.rotation + 90) % 360;
    this.applyView();
    this.markDirty();
  }

  /**
   * 水平翻转。
   *
   * 单机：提交历史并切换 flipH 标志。
   * 协同：广播 SET_GLOBAL 变换操作；房主立即生效。
   */
  flipH(): void {
    if (!this.hasImage()) {
      return;
    }
    if (this.collabMode) {
      const pl: GlobalOpPayload = new GlobalOpPayload();
      pl.hasTransform = true;
      pl.rotation = this.state.rotation;
      pl.flipH = !this.state.flipH;
      pl.flipV = this.state.flipV;
      pl.prevValid = true;
      pl.prevRotation = this.state.rotation;
      pl.prevFlipH = this.state.flipH;
      pl.prevFlipV = this.state.flipV;
      if (this.collabIsHost) {
        this.state.flipH = pl.flipH;
        this.markDirty();
      }
      this.sendOp(OpKind.SET_GLOBAL, JSON.stringify(pl));
      return;
    }
    this.commit();
    this.state.flipH = !this.state.flipH;
    this.markDirty();
  }

  /**
   * 垂直翻转。
   *
   * 单机：提交历史并切换 flipV 标志。
   * 协同：广播 SET_GLOBAL 变换操作；房主立即生效。
   */
  flipV(): void {
    if (!this.hasImage()) {
      return;
    }
    if (this.collabMode) {
      const pl: GlobalOpPayload = new GlobalOpPayload();
      pl.hasTransform = true;
      pl.rotation = this.state.rotation;
      pl.flipH = this.state.flipH;
      pl.flipV = !this.state.flipV;
      pl.prevValid = true;
      pl.prevRotation = this.state.rotation;
      pl.prevFlipH = this.state.flipH;
      pl.prevFlipV = this.state.flipV;
      if (this.collabIsHost) {
        this.state.flipV = pl.flipV;
        this.markDirty();
      }
      this.sendOp(OpKind.SET_GLOBAL, JSON.stringify(pl));
      return;
    }
    this.commit();
    this.state.flipV = !this.state.flipV;
    this.markDirty();
  }

  /**
   * 设置亮度与对比度并应用到工作像素图。
   *
   * 单机：提交快照历史后写入像素。
   * 协同：广播 SET_GLOBAL 调节操作（携带变更前调节值供撤销）；房主立即生效。
   *
   * @param b 亮度 [-100, 100]
   * @param c 对比度 [-100, 100]
   */
  async setAdjust(b: number, c: number): Promise<void> {
    if (b === this.state.brightness && c === this.state.contrast) {
      return;
    }
    if (this.collabMode) {
      const pl: GlobalOpPayload = new GlobalOpPayload();
      pl.hasAdjust = true;
      pl.brightness = b;
      pl.contrast = c;
      pl.prevValid = true;
      pl.prevBrightness = this.state.brightness;
      pl.prevContrast = this.state.contrast;
      if (this.collabIsHost) {
        this.state.brightness = b;
        this.state.contrast = c;
        await this.applyAdjust();
        this.markDirty();
      }
      this.sendOp(OpKind.SET_GLOBAL, JSON.stringify(pl));
      return;
    }
    this.commit();
    this.state.brightness = b;
    this.state.contrast = c;
    await this.applyAdjust();
    this.markDirty();
  }

  /**
   * 确保工作像素图与当前状态的调节值一致。
   *
   * 撤销 / 重做 / 恢复初始状态后调用：仅当状态中的调节值与
   * 最近已应用值不同时才重新执行像素处理，避免冗余开销。
   */
  private async ensureAdjust(): Promise<void> {
    if (this.appliedB === this.state.brightness && this.appliedC === this.state.contrast) {
      return;
    }
    await this.applyAdjust();
  }

  /**
   * 将亮度 / 对比度处理写入工作像素图。
   *
   * 像素算法（RGBA 四通道、步长 4，仅处理 RGB 不改动 Alpha）：
   * - 亮度：线性叠加 b × 2.55；
   * - 对比度：以 128 为轴心的线性伸缩，系数 cF = 259 × (c + 255) / (255 × (259 - c))；
   * - 结果钳制到 [0, 255] 防止溢出。
   *
   * 处理流程：从 originalPM 读取像素 → 内存运算 → 写入 workPM。
   * 始终基于原始像素处理，多次调节不会产生累积误差。
   */
  private async applyAdjust(): Promise<void> {
    const src: image.PixelMap | undefined = this.originalPM;
    const dst: image.PixelMap | undefined = this.workPM;
    if (src === undefined || dst === undefined) {
      return;
    }
    const buf: ArrayBuffer = new ArrayBuffer(src.getPixelBytesNumber());
    await src.readPixelsToBuffer(buf);
    const b: number = this.state.brightness;
    const c: number = this.state.contrast;
    if (b !== 0 || c !== 0) {
      const arr: Uint8Array = new Uint8Array(buf);
      const bAdd: number = b * 2.55;
      // 对比度伸缩系数（经典 259 系数法），c=0 时 cF≈1
      const cF: number = (259 * (c + 255)) / (255 * (259 - c));
      for (let i: number = 0; i < arr.length; i += 4) {
        // RGB 三通道统一叠加亮度偏移
        let v0: number = arr[i] + bAdd;
        let v1: number = arr[i + 1] + bAdd;
        let v2: number = arr[i + 2] + bAdd;
        // 对比度：围绕中灰 128 伸缩
        if (c !== 0) {
          v0 = cF * (v0 - 128) + 128;
          v1 = cF * (v1 - 128) + 128;
          v2 = cF * (v2 - 128) + 128;
        }
        // 钳制到 [0, 255]，Alpha 通道（arr[i+3]）保持不变
        arr[i] = v0 < 0 ? 0 : (v0 > 255 ? 255 : v0);
        arr[i + 1] = v1 < 0 ? 0 : (v1 > 255 ? 255 : v1);
        arr[i + 2] = v2 < 0 ? 0 : (v2 > 255 ? 255 : v2);
      }
    }
    await dst.writeBufferToPixels(buf);
    this.appliedB = b;
    this.appliedC = c;
  }

  /**
   * 在待输入位置添加文字覆盖物。
   *
   * 由文字输入对话框确认后调用；使用当前样式颜色、不透明度与字号。
   * 协同模式下分配覆盖物 id 并广播 ADD_OVERLAY 操作，同时清除输入中状态。
   *
   * @param text 文字内容（非空）
   */
  addText(text: string): void {
    if (this.pendingTextPos === undefined) {
      return;
    }
    const pos: Pt = this.pendingTextPos;
    this.pendingTextPos = undefined;
    const ov: OverlayObject = new OverlayObject(OverlayKind.TEXT, this.styleColor, 1, this.styleOpacity);
    ov.text = text;
    ov.fontSize = this.textSize;
    ov.x1 = pos.x;
    ov.y1 = pos.y;
    if (this.collabMode) {
      ov.id = util.generateRandomUUID();
      ov.author = this.collabUserId;
      this.emitAdd(ov);
      this.emitTypingPresence(false);
      return;
    }
    this.commit();
    this.state.overlays.push(ov);
    this.markDirty();
  }

  /**
   * 清除待输入文字位置（文字输入对话框取消时调用）。
   *
   * 协同模式下同时清除远端可见的「正在输入」状态。
   */
  clearPendingText(): void {
    this.pendingTextPos = undefined;
    if (this.collabMode) {
      this.emitTypingPresence(false);
    }
  }

  /**
   * 添加全图平铺版权水印。
   *
   * 水印文字为「© 鸿绘 · 版权所有」，白色、18% 不透明度；
   * 字号取图片长边的 1/16（不小于 14px），铺贴区域覆盖整个图片。
   * 协同模式下分配覆盖物 id 并广播 ADD_OVERLAY 操作。
   */
  addWatermark(): void {
    if (!this.hasImage()) {
      return;
    }
    const r: RectD = this.state.imgRect;
    const ov: OverlayObject = new OverlayObject(OverlayKind.WATERMARK, '#FFFFFF', 1, 0.18);
    ov.text = '© 鸿绘 · 版权所有';
    ov.fontSize = Math.max(14, Math.round(Math.max(r.w, r.h) / 16));
    ov.x1 = r.x;
    ov.y1 = r.y;
    ov.x2 = r.x + r.w;
    ov.y2 = r.y + r.h;
    if (this.collabMode) {
      ov.id = util.generateRandomUUID();
      ov.author = this.collabUserId;
      this.emitAdd(ov);
      return;
    }
    this.commit();
    this.state.overlays.push(ov);
    this.markDirty();
    hilog.info(HH_DOMAIN, HH_TAG, 'addWatermark done, fontSize=%{public}d, area=%{public}s x %{public}s',
      ov.fontSize, r.w.toFixed(0), r.h.toFixed(0));
  }

  /**
   * 进入裁剪模式：在图片屏幕包围盒基础上内缩 6% 生成初始裁剪框。
   */
  enterCropMode(): void {
    if (!this.hasImage()) {
      return;
    }
    const b: RectD = this.imageScreenBounds();
    const inset: number = Math.min(b.w, b.h) * 0.06;
    this.cropRect = new RectD(b.x + inset, b.y + inset, b.w - inset * 2, b.h - inset * 2);
    this.cropDragMode = 0;
    this.markDirty();
  }

  /**
   * 取消裁剪：重置拖拽状态（退出裁剪模式由 UI 侧切换工具驱动）。
   */
  cancelCrop(): void {
    this.cropDragMode = 0;
    this.markDirty();
  }

  /**
   * 应用裁剪：将屏幕坐标裁剪框换算为图像坐标并更新 imgRect。
   *
   * 裁剪框会先钳制到当前图片区域内，再四舍五入取整。
   * 协同模式下广播 SET_GLOBAL 裁剪操作（携带变更前 imgRect 供撤销）；
   * 房主立即生效，成员待广播回包生效。
   *
   * @returns 裁剪是否成功；区域任一边小于 8px 时返回 false
   */
  applyCrop(): boolean {
    const cr: RectD = this.cropRect;
    const p1: Pt = this.screenToImage(cr.x, cr.y);
    const p2: Pt = this.screenToImage(cr.x + cr.w, cr.y + cr.h);
    const r: RectD = this.state.imgRect;
    // 裁剪框两角换算到图像坐标并排序
    let x1: number = Math.min(p1.x, p2.x);
    let y1: number = Math.min(p1.y, p2.y);
    let x2: number = Math.max(p1.x, p2.x);
    let y2: number = Math.max(p1.y, p2.y);
    // 钳制到当前图片区域内
    if (x1 < r.x) {
      x1 = r.x;
    }
    if (y1 < r.y) {
      y1 = r.y;
    }
    if (x2 > r.x + r.w) {
      x2 = r.x + r.w;
    }
    if (y2 > r.y + r.h) {
      y2 = r.y + r.h;
    }
    const w: number = x2 - x1;
    const h: number = y2 - y1;
    // 区域过小视为无效裁剪
    if (w < 8 || h < 8) {
      return false;
    }
    const nr: RectD = new RectD(Math.round(x1), Math.round(y1), Math.round(w), Math.round(h));
    if (this.collabMode) {
      const pl: GlobalOpPayload = new GlobalOpPayload();
      pl.hasCrop = true;
      pl.imgX = nr.x;
      pl.imgY = nr.y;
      pl.imgW = nr.w;
      pl.imgH = nr.h;
      pl.prevValid = true;
      pl.prevImgX = r.x;
      pl.prevImgY = r.y;
      pl.prevImgW = r.w;
      pl.prevImgH = r.h;
      if (this.collabIsHost) {
        this.state.imgRect = nr;
        this.applyView();
        this.markDirty();
      }
      this.sendOp(OpKind.SET_GLOBAL, JSON.stringify(pl));
      return true;
    }
    this.commit();
    this.state.imgRect = nr;
    this.applyView();
    this.markDirty();
    return true;
  }

  /**
   * 以指定屏幕点为锚点缩放。
   *
   * 先记录锚点对应的图像坐标，钳制缩放倍率到 [MIN_ZOOM, MAX_ZOOM]
   * 后再补偿平移量，使锚点在缩放前后始终位于同一屏幕位置。
   *
   * @param sx     锚点屏幕横坐标
   * @param sy     锚点屏幕纵坐标
   * @param factor 缩放系数（相对当前 zoom 的乘数）
   */
  private zoomAt(sx: number, sy: number, factor: number): void {
    const anchor: Pt = this.screenToImage(sx, sy);
    let nz: number = this.zoom * factor;
    if (nz < MIN_ZOOM) {
      nz = MIN_ZOOM;
    } else if (nz > MAX_ZOOM) {
      nz = MAX_ZOOM;
    }
    this.zoom = nz;
    // 补偿平移：缩放后把锚点拉回原屏幕位置
    const back: Pt = this.imageToScreen(anchor);
    this.panX += sx - back.x;
    this.panY += sy - back.y;
  }

  /**
   * 收集当前所有活跃触摸点的坐标。
   *
   * @returns 触摸点坐标数组（顺序与 Map 迭代序一致）
   */
  private pinchPoints(): Pt[] {
    const arr: Pt[] = [];
    this.pointers.forEach((v: Pt) => {
      arr.push(v);
    });
    return arr;
  }

  /**
   * 初始化双指捏合手势。
   *
   * 记录初始两指间距、中点、缩放与平移基准值；
   * 同时取消进行中的绘制与擦除状态，避免手势叠加。
   */
  private startPinch(): void {
    const pts: Pt[] = this.pinchPoints();
    if (pts.length < 2) {
      return;
    }
    this.pinchActive = true;
    this.activeOverlay = undefined;
    this.lastErasePos = undefined;
    this.panning = false;
    this.pinchD0 = Math.max(1, ptDist(pts[0], pts[1]));
    this.pinchMid0 = new Pt((pts[0].x + pts[1].x) / 2, (pts[0].y + pts[1].y) / 2);
    this.pinchZoom0 = this.zoom;
    this.pinchPanX0 = this.panX;
    this.pinchPanY0 = this.panY;
  }

  /**
   * 更新双指捏合手势：基于手势起点增量计算缩放与平移。
   *
   * 每次先恢复到手势起点状态，再以当前两指间距与初始间距之比
   * 作用缩放（相对手势起点计算，避免连续乘法累积漂移），
   * 最后叠加两指中点位移实现双指拖移。
   */
  private updatePinch(): void {
    if (!this.pinchActive) {
      return;
    }
    const pts: Pt[] = this.pinchPoints();
    if (pts.length < 2) {
      this.endPinch();
      return;
    }
    const d1: number = Math.max(1, ptDist(pts[0], pts[1]));
    const m1: Pt = new Pt((pts[0].x + pts[1].x) / 2, (pts[0].y + pts[1].y) / 2);
    // 回到手势起点状态，再按比例缩放，保证手势内增量稳定
    this.zoom = this.pinchZoom0;
    this.panX = this.pinchPanX0;
    this.panY = this.pinchPanY0;
    this.zoomAt(this.pinchMid0.x, this.pinchMid0.y, d1 / this.pinchD0);
    // 双指中点位移驱动画面拖移
    this.panX += m1.x - this.pinchMid0.x;
    this.panY += m1.y - this.pinchMid0.y;
    this.markDirty();
  }

  /**
   * 结束双指捏合手势。
   *
   * 仍有手指按住时置位 pinchLatch，吞掉残留手指的后续事件，
   * 直至全部抬起，防止捏合后松开一指被误判为绘制起笔。
   */
  private endPinch(): void {
    if (this.pinchActive) {
      this.pinchActive = false;
      this.pinchLatch = this.pointers.size > 0;
    }
  }

  /**
   * 触摸事件入口：维护触摸点表并进行手势仲裁后分发。
   *
   * 仲裁规则（裁剪工具下禁用捏合，直接走单指分支）：
   * 1. 活跃触摸点 ≥ 2：进入 / 更新双指捏合（缩放 + 双指拖移）；
   * 2. 捏合进行中触点不足 2：结束捏合；
   * 3. 捏合刚结束（latch）：吞掉事件直至所有手指抬起；
   * 4. 其余情况：按单指事件分发到 handleDown / handleMove / handleUp。
   *
   * @param event 画布触摸事件
   */
  onTouch(event: TouchEvent): void {
    if (!this.hasImage()) {
      return;
    }
    const changed: TouchObject[] = event.changedTouches;
    // 维护活跃触摸点表：Down / Move 更新坐标，Up / Cancel 移除
    for (let i: number = 0; i < changed.length; i++) {
      const t: TouchObject = changed[i];
      if (t.type === TouchType.Down) {
        this.pointers.set(t.id, new Pt(t.x, t.y));
      } else if (t.type === TouchType.Move) {
        if (this.pointers.has(t.id)) {
          this.pointers.set(t.id, new Pt(t.x, t.y));
        }
      } else {
        this.pointers.delete(t.id);
      }
    }
    // 非裁剪工具下进行双指捏合仲裁
    if (this.tool !== ToolKind.CROP) {
      if (this.pointers.size >= 2) {
        if (!this.pinchActive) {
          this.startPinch();
        }
        this.updatePinch();
        return;
      }
      if (this.pinchActive) {
        this.endPinch();
        return;
      }
      // 捏合后的残留手指：等待全部抬起，期间不响应绘制
      if (this.pinchLatch) {
        if (this.pointers.size === 0) {
          this.pinchLatch = false;
        }
        return;
      }
    }
    // 单指事件按类型分发
    for (let i: number = 0; i < changed.length; i++) {
      const t: TouchObject = changed[i];
      if (t.type === TouchType.Down) {
        this.handleDown(t);
      } else if (t.type === TouchType.Move) {
        this.handleMove(t);
      } else if (t.type === TouchType.Up) {
        this.handleUp(t);
      }
    }
    this.markDirty();
  }

  /**
   * 单指按下处理：按当前工具初始化手势状态。
   *
   * - CROP：进入裁剪框拖拽判定（cropDown）；
   * - NONE / ADJUST / TEXT：开始画面平移（TEXT 在抬手时再判定是否为点击）；
   * - BRUSH：创建活动笔迹覆盖物并记录采样起点；
   * - ERASER：开始一次擦除手势并执行首次擦除；
   * - DOT：立即提交一个圆点覆盖物；
   * - LINE / RECT / CIRCLE / ELLIPSE：创建两端重合于触点的活动图形覆盖物。
   *
   * @param t 触摸点信息
   */
  private handleDown(t: TouchObject): void {
    this.dragStart = new Pt(t.x, t.y);
    this.dragLast = new Pt(t.x, t.y);
    this.dragMoved = false;
    if (this.tool === ToolKind.CROP) {
      this.cropDown(t.x, t.y);
      return;
    }
    if (this.tool === ToolKind.NONE || this.tool === ToolKind.ADJUST || this.tool === ToolKind.TEXT) {
      // 浏览类工具：按下即进入平移模式
      this.panning = true;
      this.panStartX = this.panX;
      this.panStartY = this.panY;
      return;
    }
    const p: Pt = this.screenToImage(t.x, t.y);
    if (this.tool === ToolKind.BRUSH) {
      // 画笔：创建笔迹覆盖物并压入首个采样点
      const ov: OverlayObject = new OverlayObject(OverlayKind.STROKE, this.styleColor, this.styleWidth, this.styleOpacity);
      if (this.collabMode) {
        ov.id = util.generateRandomUUID();
        ov.author = this.collabUserId;
      }
      ov.pts.push(new Pt(p.x, p.y));
      this.activeOverlay = ov;
      this.lastSampleScreen = new Pt(t.x, t.y);
    } else if (this.tool === ToolKind.ERASER) {
      // 橡皮：重置单次手势历史提交锁并执行首次擦除
      this.eraseCommitted = false;
      this.eraseRemoved = [];
      this.lastErasePos = new Pt(t.x, t.y);
      this.eraseAt(p);
    } else if (this.tool === ToolKind.DOT) {
      // 圆点：按下立即生成并提交，无需等待抬手
      const ov: OverlayObject = new OverlayObject(OverlayKind.DOT, this.styleColor, this.styleWidth, this.styleOpacity);
      ov.x1 = p.x;
      ov.y1 = p.y;
      if (this.collabMode) {
        ov.id = util.generateRandomUUID();
        ov.author = this.collabUserId;
        this.emitAdd(ov);
      } else {
        this.commit();
        this.state.overlays.push(ov);
      }
    } else {
      // 直线 / 矩形 / 圆形 / 椭圆：创建两端重合的活动覆盖物，拖动时更新终点
      let kind: OverlayKind = OverlayKind.LINE;
      if (this.tool === ToolKind.RECT) {
        kind = OverlayKind.RECT;
      } else if (this.tool === ToolKind.CIRCLE) {
        kind = OverlayKind.CIRCLE;
      } else if (this.tool === ToolKind.ELLIPSE) {
        kind = OverlayKind.ELLIPSE;
      }
      const ov: OverlayObject = new OverlayObject(kind, this.styleColor, this.styleWidth, this.styleOpacity);
      if (this.collabMode) {
        ov.id = util.generateRandomUUID();
        ov.author = this.collabUserId;
      }
      ov.x1 = p.x;
      ov.y1 = p.y;
      ov.x2 = p.x;
      ov.y2 = p.y;
      this.activeOverlay = ov;
    }
    // 协同：把按下位置与当前草稿作为在线状态外发（远端显示彩色光标 / 草稿预览）
    if (this.collabMode) {
      this.emitCursorPresence(t.x, t.y);
    }
  }

  /**
   * 单指移动处理：按工具更新绘制内容或平移画面。
   *
   * 画笔在距上次采样点超过 2.5vp 时才追加新点，平衡笔迹平滑度与数据量；
   * 平移以按下位置为基准计算偏移，保证跟手。
   *
   * @param t 触摸点信息
   */
  private handleMove(t: TouchObject): void {
    if (ptDist(new Pt(t.x, t.y), this.dragLast) > 2) {
      this.dragMoved = true;
    }
    this.dragLast = new Pt(t.x, t.y);
    if (this.tool === ToolKind.CROP) {
      this.cropMove(t.x, t.y);
      return;
    }
    // 平移模式：以按下点为基准更新偏移
    if (this.panning) {
      this.panX = this.panStartX + (t.x - this.dragStart.x);
      this.panY = this.panStartY + (t.y - this.dragStart.y);
      return;
    }
    const p: Pt = this.screenToImage(t.x, t.y);
    if (this.tool === ToolKind.BRUSH && this.activeOverlay !== undefined) {
      // 采样间距过滤：屏幕距离超过 2.5vp 才记录新点
      const cur: Pt = new Pt(t.x, t.y);
      if (ptDist(cur, this.lastSampleScreen) > 2.5) {
        this.activeOverlay.pts.push(p);
        this.lastSampleScreen = cur;
      }
    } else if (this.tool === ToolKind.ERASER) {
      this.lastErasePos = new Pt(t.x, t.y);
      this.eraseAt(p);
    } else if (this.activeOverlay !== undefined) {
      // 图形类：更新对角线终点
      this.activeOverlay.x2 = p.x;
      this.activeOverlay.y2 = p.y;
    }
    // 协同：绘制过程中持续外发光标与草稿（会话层节流）
    if (this.collabMode) {
      this.emitCursorPresence(t.x, t.y);
    }
  }

  /**
   * 单指抬起处理：提交或丢弃当前手势结果。
   *
   * - 图形类覆盖物（非笔迹）在屏幕上的拖动距离不足 3vp 时视为误触丢弃；
   * - 文字工具：位移小于 10vp 判定为点击，记录待输入位置并请求 UI 弹窗；
   * - 其余绘制结果提交历史并写入状态。
   *
   * @param t 触摸点信息
   */
  private handleUp(t: TouchObject): void {
    if (this.tool === ToolKind.CROP) {
      this.cropDragMode = 0;
      return;
    }
    if (this.tool === ToolKind.TEXT) {
      this.panning = false;
      // 位移小于 10vp 判定为点击：记录待输入位置并请求弹出输入框
      const d: number = ptDist(new Pt(t.x, t.y), this.dragStart);
      if (d < 10 && this.pendingTextPos === undefined) {
        this.pendingTextPos = this.screenToImage(t.x, t.y);
        this.onRequestText();
        // 协同：外发「正在输入」状态（远端显示输入位置提示）
        if (this.collabMode) {
          this.emitTypingPresence(true);
        }
      }
      return;
    }
    if (this.panning) {
      this.panning = false;
      return;
    }
    if (this.activeOverlay !== undefined) {
      const ov: OverlayObject = this.activeOverlay;
      let ok: boolean = true;
      // 非笔迹覆盖物：按屏幕拖动距离过滤误触（不足 3vp 丢弃）
      if (ov.kind !== OverlayKind.STROKE) {
        const dx: number = (ov.x2 - ov.x1) * this.scale();
        const dy: number = (ov.y2 - ov.y1) * this.scale();
        ok = Math.sqrt(dx * dx + dy * dy) > 3;
      }
      if (ok) {
        if (this.collabMode) {
          // 协同：本机先乐观入列，再广播 ADD_OVERLAY 操作
          this.emitAdd(ov);
        } else {
          this.commit();
          this.state.overlays.push(ov);
        }
      }
      this.activeOverlay = undefined;
    }
    if (this.tool === ToolKind.ERASER) {
      this.lastErasePos = undefined;
      // 协同：擦除手势结束，把本次删除汇总为 ERASE_OVERLAYS 操作广播
      if (this.collabMode) {
        this.emitErase();
      }
    }
    // 协同：手势结束，清除远端可见的光标与草稿状态
    if (this.collabMode) {
      this.emitGestureEndPresence();
    }
  }

  /**
   * 在指定图像坐标处执行擦除。
   *
   * 擦除半径按当前缩放换算为图像像素（屏幕半径 / 总缩放比），
   * 命中判定交给 overlayHit，被命中的覆盖物整条移除；
   * 单机模式下一次擦除手势内首次产生删除时提交历史快照（eraseCommitted 锁）；
   * 协同模式下不提交快照，改为把被删覆盖物累计到 eraseRemoved，
   * 手势结束时汇总为 ERASE_OVERLAYS 操作广播。
   *
   * @param p 擦除中心（图像坐标）
   */
  private eraseAt(p: Pt): void {
    const tol: number = this.eraserRadius / this.scale();
    let removed: boolean = false;
    const kept: OverlayObject[] = [];
    const list: OverlayObject[] = this.state.overlays;
    for (let i: number = 0; i < list.length; i++) {
      if (!this.overlayHit(list[i], p, tol)) {
        kept.push(list[i]);
      } else {
        removed = true;
        if (this.collabMode) {
          this.eraseRemoved.push(list[i]);
        }
      }
    }
    if (removed) {
      if (!this.collabMode) {
        // 一次手势仅提交一次历史，后续连续擦除不重复入栈
        if (!this.eraseCommitted) {
          this.commit();
          this.eraseCommitted = true;
        }
      }
      this.state.overlays = kept;
    }
  }

  /**
   * 判断覆盖物是否被橡皮命中。
   *
   * 先用包围盒 + 容差（含描边宽度的一半）做粗筛快速排除，
   * 再按类型精确判定：笔迹逐段计算点到线段距离（单点笔迹退化为点距），
   * 直线按线段距离，其余类型通过粗筛即视为命中。
   *
   * @param ov  待检测覆盖物
   * @param p   擦除中心（图像坐标）
   * @param tol 擦除半径（图像像素）
   * @returns 是否命中
   */
  private overlayHit(ov: OverlayObject, p: Pt, tol: number): boolean {
    const box: RectD = ov.bbox();
    const reach: number = tol + ov.strokeWidth / 2;
    // 粗筛：超出包围盒加容差范围直接排除
    if (p.x < box.x - reach || p.x > box.x + box.w + reach || p.y < box.y - reach || p.y > box.y + box.h + reach) {
      return false;
    }
    if (ov.kind === OverlayKind.STROKE) {
      const pts: Pt[] = ov.pts;
      // 单点笔迹：直接按点距判定
      if (pts.length === 1) {
        return ptDist(p, pts[0]) <= reach;
      }
      // 多点笔迹：逐段判定点到线段距离
      for (let i: number = 0; i < pts.length - 1; i++) {
        if (pointSegDist(p.x, p.y, pts[i].x, pts[i].y, pts[i + 1].x, pts[i + 1].y) <= reach) {
          return true;
        }
      }
      return false;
    }
    if (ov.kind === OverlayKind.LINE) {
      return pointSegDist(p.x, p.y, ov.x1, ov.y1, ov.x2, ov.y2) <= reach;
    }
    // 矩形 / 圆形 / 椭圆 / 圆点 / 文字 / 水印：通过粗筛即命中
    return true;
  }

  /**
   * 裁剪框按下判定：根据触点位置确定拖拽模式。
   *
   * 优先命中四角手柄（判定半径 22vp，对应 cropDragMode 2-5），
   * 框内为整体移动（模式 1），框外则从触点（钳制到图片范围内）
   * 新建 1×1 裁剪框（模式 6）。
   *
   * @param sx 触点屏幕横坐标
   * @param sy 触点屏幕纵坐标
   */
  private cropDown(sx: number, sy: number): void {
    const H: number = 22;
    const cr: RectD = this.cropRect;
    const tl: Pt = new Pt(cr.x, cr.y);
    const tr: Pt = new Pt(cr.x + cr.w, cr.y);
    const bl: Pt = new Pt(cr.x, cr.y + cr.h);
    const br: Pt = new Pt(cr.x + cr.w, cr.y + cr.h);
    const p: Pt = new Pt(sx, sy);
    this.cropStartRect = new RectD(cr.x, cr.y, cr.w, cr.h);
    // 依次判定四角手柄：左上 / 右上 / 左下 / 右下
    if (ptDist(p, tl) <= H) {
      this.cropDragMode = 2;
    } else if (ptDist(p, tr) <= H) {
      this.cropDragMode = 3;
    } else if (ptDist(p, bl) <= H) {
      this.cropDragMode = 4;
    } else if (ptDist(p, br) <= H) {
      this.cropDragMode = 5;
    } else if (sx >= cr.x && sx <= cr.x + cr.w && sy >= cr.y && sy <= cr.y + cr.h) {
      // 框内：整体移动模式
      this.cropDragMode = 1;
    } else {
      // 框外：从触点处新建裁剪框（钳制到图片范围内，初始 1×1）
      this.cropDragMode = 6;
      const b: RectD = this.imageScreenBounds();
      const cx: number = Math.min(Math.max(sx, b.x), b.x + b.w);
      const cy: number = Math.min(Math.max(sy, b.y), b.y + b.h);
      this.cropRect = new RectD(cx, cy, 1, 1);
    }
  }

  /**
   * 裁剪框拖拽更新：按 cropDragMode 更新裁剪框。
   *
   * 所有位置均钳制在图片屏幕范围内；
   * 模式 1 平移整体（保持尺寸），模式 2-5 固定对角调整，
   * 模式 6 以按下点为起点框选新区域。
   *
   * @param sx 触点屏幕横坐标
   * @param sy 触点屏幕纵坐标
   */
  private cropMove(sx: number, sy: number): void {
    if (this.cropDragMode === 0) {
      return;
    }
    const b: RectD = this.imageScreenBounds();
    // 当前触点钳制到图片范围内
    const cx: number = Math.min(Math.max(sx, b.x), b.x + b.w);
    const cy: number = Math.min(Math.max(sy, b.y), b.y + b.h);
    const base: RectD = this.cropStartRect;
    if (this.cropDragMode === 1) {
      // 整体平移：按拖拽增量移动并钳制到图片边界内
      let nx: number = base.x + (cx - this.dragStart.x);
      let ny: number = base.y + (cy - this.dragStart.y);
      if (nx < b.x) {
        nx = b.x;
      }
      if (ny < b.y) {
        ny = b.y;
      }
      if (nx + base.w > b.x + b.w) {
        nx = b.x + b.w - base.w;
      }
      if (ny + base.h > b.y + b.h) {
        ny = b.y + b.h - base.h;
      }
      this.cropRect = new RectD(nx, ny, base.w, base.h);
    } else if (this.cropDragMode === 2) {
      // 左上角：固定右下角
      this.cropRect = normRect(cx, cy, base.x + base.w, base.y + base.h);
    } else if (this.cropDragMode === 3) {
      // 右上角：固定左下角
      this.cropRect = normRect(cx, cy, base.x, base.y + base.h);
    } else if (this.cropDragMode === 4) {
      // 左下角：固定右上角
      this.cropRect = normRect(cx, cy, base.x + base.w, base.y);
    } else if (this.cropDragMode === 5) {
      // 右下角：固定左上角
      this.cropRect = normRect(cx, cy, base.x, base.y);
    } else {
      // 框外新建：以按下点为起点、当前触点为终点框选
      this.cropRect = normRect(this.dragStart.x, this.dragStart.y, cx, cy);
    }
  }

  // ==================== 协同编辑支持 ====================

  /**
   * 设置 / 退出协同模式。
   *
   * 会话在加入成功或离开时调用：
   * - 开启：记录本机身份，本机后续编辑改走操作外发路径；
   * - 关闭：清空本机操作记录与远端在线状态，保留画布上已有内容。
   *
   * @param on       是否处于协同模式
   * @param isHost   本机是否为房主
   * @param userId   本机用户标识
   * @param userName 本机昵称
   */
  setCollabMode(on: boolean, isHost: boolean, userId: string, userName: string): void {
    this.collabMode = on;
    this.collabIsHost = isHost;
    this.collabUserId = userId;
    this.collabUserName = userName;
    this.myOps = [];
    this.eraseRemoved = [];
    if (!on) {
      this.clearRemoteUsers();
    }
    hilog.info(HH_DOMAIN, HH_TAG, 'setCollabMode on=%{public}s, host=%{public}s',
      on.toString(), isHost.toString());
  }

  /**
   * 判断指定 id 的覆盖物是否已存在（远端 ADD 应用幂等去重）。
   *
   * @param id 覆盖物 id
   * @returns 已存在返回 true
   */
  private hasOverlayId(id: string): boolean {
    if (id.length === 0) {
      return false;
    }
    const list: OverlayObject[] = this.state.overlays;
    for (let i: number = 0; i < list.length; i++) {
      if (list[i].id === id) {
        return true;
      }
    }
    return false;
  }

  /**
   * 按 id 移除覆盖物（协同撤销 ADD 的逆向操作）。
   *
   * @param id 覆盖物 id
   */
  private removeOverlayById(id: string): void {
    if (id.length === 0) {
      return;
    }
    const kept: OverlayObject[] = [];
    let removed: boolean = false;
    const list: OverlayObject[] = this.state.overlays;
    for (let i: number = 0; i < list.length; i++) {
      if (list[i].id === id) {
        removed = true;
      } else {
        kept.push(list[i]);
      }
    }
    if (removed) {
      this.state.overlays = kept;
      this.markDirty();
    }
  }

  /**
   * 从本机已提交操作列表中移除指定操作（撤销回包后清理账目）。
   *
   * @param opId 操作标识
   */
  private removeMyOp(opId: string): void {
    for (let i: number = 0; i < this.myOps.length; i++) {
      if (this.myOps[i].opId === opId) {
        this.myOps.splice(i, 1);
        return;
      }
    }
  }

  /**
   * 构造一个携带本机身份的协同操作。
   *
   * @param kind    操作类型
   * @param payload 操作载荷 JSON
   * @returns 新操作
   */
  private newOp(kind: OpKind, payload: string): EditOp {
    const op: EditOp = new EditOp();
    op.opId = util.generateRandomUUID();
    op.userId = this.collabUserId;
    op.userName = this.collabUserName;
    op.kind = kind;
    op.payload = payload;
    op.ts = Date.now();
    return op;
  }

  /**
   * 构造并外发一个不进入本机撤销账目的操作
   * （SET_GLOBAL / UNDO_MINE：不可被再次撤销）。
   *
   * @param kind    操作类型
   * @param payload 操作载荷 JSON
   */
  private sendOp(kind: OpKind, payload: string): void {
    this.onOp(this.newOp(kind, payload));
  }

  /**
   * 乐观应用并广播一个新增覆盖物操作。
   *
   * 本机立即入列（乐观生效），操作进入 myOps 账目供协同撤销；
   * 接收端经会话去重后幂等应用。
   *
   * @param ov 已分配 id / author 的覆盖物
   */
  private emitAdd(ov: OverlayObject): void {
    this.state.overlays.push(ov);
    const pl: AddOpPayload = new AddOpPayload();
    pl.overlay = overlayToJson(ov);
    const op: EditOp = this.newOp(OpKind.ADD_OVERLAY, JSON.stringify(pl));
    this.myOps.push(op);
    this.onOp(op);
  }

  /**
   * 把本次擦除手势累计删除的覆盖物汇总为 ERASE_OVERLAYS 操作广播。
   *
   * 载荷携带被删 id 列表与覆盖物 JSON 列表（后者供协同撤销恢复）。
   */
  private emitErase(): void {
    const n: number = this.eraseRemoved.length;
    if (n === 0) {
      return;
    }
    const pl: EraseOpPayload = new EraseOpPayload();
    const ids: string[] = [];
    const jsons: string[] = [];
    for (let i: number = 0; i < n; i++) {
      ids.push(this.eraseRemoved[i].id);
      jsons.push(overlayToJson(this.eraseRemoved[i]));
    }
    pl.ids = ids.join(',');
    pl.overlays = jsons;
    this.eraseRemoved = [];
    const op: EditOp = this.newOp(OpKind.ERASE_OVERLAYS, JSON.stringify(pl));
    this.myOps.push(op);
    this.onOp(op);
  }

  /**
   * 外发触摸中的光标位置与当前草稿（远端显示彩色光标 / 实时笔迹预览）。
   *
   * @param sx 触点屏幕横坐标
   * @param sy 触点屏幕纵坐标
   */
  private emitCursorPresence(sx: number, sy: number): void {
    if (!this.collabMode) {
      return;
    }
    const p: PresencePayload = new PresencePayload();
    p.tool = this.tool;
    const ip: Pt = this.screenToImage(sx, sy);
    p.cursorX = ip.x;
    p.cursorY = ip.y;
    if (this.activeOverlay !== undefined) {
      p.draft = overlayToJson(this.activeOverlay);
    }
    this.onPresenceOut(p);
  }

  /**
   * 外发手势结束状态（清除远端可见的光标与草稿）。
   */
  private emitGestureEndPresence(): void {
    if (!this.collabMode) {
      return;
    }
    const p: PresencePayload = new PresencePayload();
    p.tool = this.tool;
    p.cursorX = -1;
    p.cursorY = -1;
    p.draft = '';
    this.onPresenceOut(p);
  }

  /**
   * 外发文字输入状态。
   *
   * @param typing true 表示进入输入（携带待输入位置），false 表示结束输入
   */
  private emitTypingPresence(typing: boolean): void {
    if (!this.collabMode) {
      return;
    }
    const p: PresencePayload = new PresencePayload();
    p.typing = typing;
    if (typing && this.pendingTextPos !== undefined) {
      p.typingX = this.pendingTextPos.x;
      p.typingY = this.pendingTextPos.y;
    } else {
      p.typingX = -1;
      p.typingY = -1;
    }
    p.cursorX = -1;
    p.cursorY = -1;
    this.onPresenceOut(p);
  }

  /**
   * 协同撤销：撤销本机最近一次已提交的操作。
   *
   * 通过 UNDO_MINE 操作广播被撤操作的逆：
   * - ADD_OVERLAY   → 按 id 移除该覆盖物；
   * - ERASE_OVERLAYS→ 按 JSON 恢复被删覆盖物；
   * - SET_GLOBAL    → 恢复载荷中记录的变更前快照。
   * 房主立即应用逆操作并广播；成员发出后待房主广播回包应用。
   * RESET 与 UNDO_MINE 本身不在撤销范围内。
   */
  private async collabUndo(): Promise<void> {
    const lastIdx: number = this.myOps.length - 1;
    if (lastIdx < 0) {
      return;
    }
    const target: EditOp = this.myOps[lastIdx];
    this.myOps.splice(lastIdx, 1);
    const pl: UndoOpPayload = new UndoOpPayload();
    pl.inner = opToJson(target);
    if (this.collabIsHost) {
      await this.applyInverse(target);
    }
    this.sendOp(OpKind.UNDO_MINE, JSON.stringify(pl));
  }

  /**
   * 应用一个远端（或本机回包）协同操作。
   *
   * 由会话层去重后按定序顺序调用：
   * - 本机 ADD / ERASE 回包：乐观应用已生效，直接跳过；
   * - 本机 SET_GLOBAL / UNDO_MINE 回包：应用载荷（成员端延迟生效点）；
   * - 他人操作：按载荷完整应用。
   *
   * @param op 待应用操作（已通过会话去重）
   */
  async applyRemoteOp(op: EditOp): Promise<void> {
    const isSelf: boolean = op.userId === this.collabUserId && this.collabUserId.length > 0;
    if (op.kind === OpKind.ADD_OVERLAY) {
      if (isSelf) {
        return;
      }
      const pl: AddOpPayload | undefined = addPlFromJson(op.payload);
      if (pl === undefined) {
        return;
      }
      const ov: OverlayObject | undefined = overlayFromJson(pl.overlay);
      if (ov === undefined || ov.id.length === 0 || this.hasOverlayId(ov.id)) {
        return;
      }
      this.state.overlays.push(ov);
      this.markDirty();
      return;
    }
    if (op.kind === OpKind.ERASE_OVERLAYS) {
      if (isSelf) {
        return;
      }
      const pl: EraseOpPayload | undefined = erasePlFromJson(op.payload);
      if (pl === undefined) {
        return;
      }
      const ids: string[] = splitIds(pl.ids);
      if (ids.length === 0) {
        return;
      }
      const kept: OverlayObject[] = [];
      let removed: boolean = false;
      const list: OverlayObject[] = this.state.overlays;
      for (let i: number = 0; i < list.length; i++) {
        if (ids.indexOf(list[i].id) < 0) {
          kept.push(list[i]);
        } else {
          removed = true;
        }
      }
      if (removed) {
        this.state.overlays = kept;
        this.markDirty();
      }
      return;
    }
    if (op.kind === OpKind.SET_GLOBAL) {
      const pl: GlobalOpPayload | undefined = globalPlFromJson(op.payload);
      if (pl === undefined) {
        return;
      }
      await this.applyGlobalPl(pl);
      return;
    }
    if (op.kind === OpKind.UNDO_MINE) {
      const pl: UndoOpPayload | undefined = undoPlFromJson(op.payload);
      if (pl === undefined) {
        return;
      }
      const inner: EditOp | undefined = opFromJson(pl.inner);
      if (inner === undefined) {
        return;
      }
      if (isSelf) {
        this.removeMyOp(inner.opId);
      }
      await this.applyInverse(inner);
      return;
    }
  }

  /**
   * 应用 SET_GLOBAL 载荷（绝对值写入）。
   *
   * 按载荷标志分别作用：isReset 整体重置、hasTransform 变换、
   * hasAdjust 调节（写入像素）、hasCrop 裁剪区域；应用后请求重绘。
   *
   * @param pl 载荷
   */
  private async applyGlobalPl(pl: GlobalOpPayload): Promise<void> {
    if (pl.isReset) {
      this.doResetMutation();
      await this.ensureAdjust();
      this.markDirty();
      return;
    }
    let needAdjust: boolean = false;
    if (pl.hasTransform) {
      this.state.rotation = pl.rotation;
      this.state.flipH = pl.flipH;
      this.state.flipV = pl.flipV;
      this.applyView();
    }
    if (pl.hasAdjust) {
      this.state.brightness = pl.brightness;
      this.state.contrast = pl.contrast;
      needAdjust = true;
    }
    if (pl.hasCrop) {
      this.state.imgRect = new RectD(pl.imgX, pl.imgY, pl.imgW, pl.imgH);
      this.applyView();
    }
    if (needAdjust) {
      await this.applyAdjust();
    }
    this.markDirty();
  }

  /**
   * 应用一个操作的逆（协同撤销的各端重放）。
   *
   * - ADD_OVERLAY   → 按 id 移除；
   * - ERASE_OVERLAYS→ 按载荷中的覆盖物 JSON 恢复（幂等：已存在则跳过）；
   * - SET_GLOBAL    → 仅恢复与载荷 has* 标志对应的 prev* 快照字段。
   *
   * @param inner 被撤销的原始操作
   */
  private async applyInverse(inner: EditOp): Promise<void> {
    if (inner.kind === OpKind.ADD_OVERLAY) {
      const pl: AddOpPayload | undefined = addPlFromJson(inner.payload);
      if (pl === undefined) {
        return;
      }
      const ov: OverlayObject | undefined = overlayFromJson(pl.overlay);
      if (ov === undefined) {
        return;
      }
      this.removeOverlayById(ov.id);
      return;
    }
    if (inner.kind === OpKind.ERASE_OVERLAYS) {
      const pl: EraseOpPayload | undefined = erasePlFromJson(inner.payload);
      if (pl === undefined) {
        return;
      }
      let added: boolean = false;
      for (let i: number = 0; i < pl.overlays.length; i++) {
        const ov: OverlayObject | undefined = overlayFromJson(pl.overlays[i]);
        if (ov !== undefined && ov.id.length > 0 && !this.hasOverlayId(ov.id)) {
          this.state.overlays.push(ov);
          added = true;
        }
      }
      if (added) {
        this.markDirty();
      }
      return;
    }
    if (inner.kind === OpKind.SET_GLOBAL) {
      const pl: GlobalOpPayload | undefined = globalPlFromJson(inner.payload);
      if (pl === undefined || !pl.prevValid || pl.isReset) {
        return;
      }
      let needAdjust: boolean = false;
      if (pl.hasTransform) {
        this.state.rotation = pl.prevRotation;
        this.state.flipH = pl.prevFlipH;
        this.state.flipV = pl.prevFlipV;
        this.applyView();
      }
      if (pl.hasAdjust) {
        this.state.brightness = pl.prevBrightness;
        this.state.contrast = pl.prevContrast;
        needAdjust = true;
      }
      if (pl.hasCrop) {
        this.state.imgRect = new RectD(pl.prevImgX, pl.prevImgY, pl.prevImgW, pl.prevImgH);
        this.applyView();
      }
      if (needAdjust) {
        await this.applyAdjust();
      }
      this.markDirty();
      return;
    }
  }

  /**
   * 更新远端成员在线状态（光标 / 草稿 / 输入中）。
   *
   * 由会话层在收到 PRESENCE 消息时调用；草稿 JSON 在此解析一次并缓存，
   * 绘制时直接使用缓存对象，避免每帧反序列化。
   *
   * @param userId     成员用户标识
   * @param userName   成员昵称
   * @param colorIndex 成员颜色序号
   * @param presence   瞬态状态
   */
  updateRemotePresence(userId: string, userName: string, colorIndex: number, presence: PresencePayload): void {
    if (userId.length === 0 || userId === this.collabUserId) {
      return;
    }
    let rp: RemotePresence | undefined = this.remoteUsers.get(userId);
    if (rp === undefined) {
      rp = new RemotePresence();
      rp.userId = userId;
      this.remoteUsers.set(userId, rp);
    }
    rp.userName = userName;
    rp.colorIndex = colorIndex;
    rp.color = memberColor(colorIndex);
    rp.presence = presence;
    rp.draftOv = presence.draft.length > 0 ? overlayFromJson(presence.draft) : undefined;
    rp.lastTs = Date.now();
    this.markDirty();
  }

  /**
   * 移除一个远端成员的在线状态（成员离开 / 掉线时由会话调用）。
   *
   * @param userId 成员用户标识
   */
  removeRemoteUser(userId: string): void {
    if (this.remoteUsers.delete(userId)) {
      this.markDirty();
    }
  }

  /**
   * 清空全部远端在线状态（退出协同时调用）。
   */
  clearRemoteUsers(): void {
    if (this.remoteUsers.size > 0) {
      this.remoteUsers.clear();
      this.markDirty();
    }
  }

  /**
   * 在线状态过期检查（会话层 1 秒定时调用）。
   *
   * 超过 3 秒未收到更新的成员视为暂时离屏：
   * 清除其光标 / 草稿 / 输入显示（保留成员条目，成员表由 ROSTER 驱动）。
   */
  tickPresence(): void {
    if (this.remoteUsers.size === 0) {
      return;
    }
    const now: number = Date.now();
    let changed: boolean = false;
    this.remoteUsers.forEach((rp: RemotePresence): void => {
      const p: PresencePayload = rp.presence;
      if (now - rp.lastTs > 3000 && (p.cursorX >= 0 || p.draft.length > 0 || p.typing)) {
        rp.presence = new PresencePayload();
        rp.draftOv = undefined;
        changed = true;
      }
    });
    if (changed) {
      this.markDirty();
    }
  }

  /**
   * 绘制远端成员的屏幕层在线状态：彩色光标点、昵称名签、
   * 橡皮工具的擦除范围圈与「正在输入」提示。
   *
   * 超过 3 秒未更新的成员跳过绘制。
   *
   * @param ctx 页面画布的 2D 渲染上下文
   */
  private drawRemotePresence(ctx: CanvasRenderingContext2D): void {
    const now: number = Date.now();
    this.remoteUsers.forEach((rp: RemotePresence): void => {
      if (now - rp.lastTs > 3000) {
        return;
      }
      const p: PresencePayload = rp.presence;
      if (p.cursorX >= 0 && p.cursorY >= 0) {
        const sp: Pt = this.imageToScreen(new Pt(p.cursorX, p.cursorY));
        // 光标点：成员色实心圆 + 白色描边圈
        ctx.beginPath();
        ctx.arc(sp.x, sp.y, 5, 0, Math.PI * 2);
        ctx.fillStyle = rp.color;
        ctx.fill();
        ctx.beginPath();
        ctx.arc(sp.x, sp.y, 6.5, 0, Math.PI * 2);
        ctx.strokeStyle = '#FFFFFF';
        ctx.lineWidth = 1.5;
        ctx.stroke();
        this.drawNameTag(ctx, sp.x + 10, sp.y - 14, rp.userName, rp.color);
        // 橡皮工具：显示远端擦除范围（半径取本机橡皮半径，近似展示）
        if (p.tool === ToolKind.ERASER) {
          ctx.beginPath();
          ctx.arc(sp.x, sp.y, this.eraserRadius, 0, Math.PI * 2);
          ctx.strokeStyle = rp.color;
          ctx.lineWidth = 1.5;
          ctx.stroke();
        }
      }
      if (p.typing && p.typingX >= 0 && p.typingY >= 0) {
        const sp: Pt = this.imageToScreen(new Pt(p.typingX, p.typingY));
        const label: string = (rp.userName.length > 0 ? rp.userName : '协作者') + ' 正在输入…';
        this.drawNameTag(ctx, sp.x, sp.y - 20, label, rp.color);
      }
    });
  }

  /**
   * 绘制成员色底白字的昵称名签。
   *
   * 名签自动钳制在画布范围内，避免贴边时被裁切。
   *
   * @param ctx   渲染上下文
   * @param x     名签左上角目标横坐标（屏幕坐标）
   * @param y     名签左上角目标纵坐标（屏幕坐标）
   * @param text  文本
   * @param color 名签底色（成员色）
   */
  private drawNameTag(ctx: CanvasRenderingContext2D, x: number, y: number, text: string, color: string): void {
    const label: string = text.length > 0 ? text : '协作者';
    ctx.save();
    ctx.font = '11vp sans-serif';
    ctx.textAlign = 'left';
    ctx.textBaseline = 'middle';
    const w: number = ctx.measureText(label).width + 12;
    const h: number = 18;
    // 钳制到画布范围内
    let tx: number = x;
    if (tx + w > this.vpW - 4) {
      tx = this.vpW - 4 - w;
    }
    if (tx < 4) {
      tx = 4;
    }
    let ty: number = y;
    if (ty < 4) {
      ty = 4;
    }
    if (ty + h > this.vpH - 4) {
      ty = this.vpH - 4 - h;
    }
    ctx.fillStyle = color;
    ctx.fillRect(tx, ty, w, h);
    ctx.fillStyle = '#FFFFFF';
    ctx.fillText(label, tx + 6, ty + h / 2);
    ctx.restore();
  }

  /**
   * 将当前编辑状态绘制到屏幕画布。
   *
   * 渲染顺序：
   * 1. 清屏并填充背景；未加载图片时绘制引导文案后返回；
   * 2. 变换链：平移（视口中心 + 用户平移）→ 翻转 → 旋转 → 缩放；
   * 3. 裁剪到 imgRect 后绘制工作像素图，再平移到图像坐标系原点，
   *    以图像绝对坐标绘制全部覆盖物（含活动覆盖物）；
   * 4. 恢复变换后叠加屏幕坐标层：裁剪模式遮罩与橡皮光标圈。
   *
   * @param ctx 页面画布的 2D 渲染上下文
   */
  draw(ctx: CanvasRenderingContext2D): void {
    if (this.vpW <= 0 || this.vpH <= 0) {
      return;
    }
    ctx.clearRect(0, 0, this.vpW, this.vpH);
    ctx.fillStyle = '#1F1F1F';
    ctx.fillRect(0, 0, this.vpW, this.vpH);
    const pm: image.PixelMap | undefined = this.workPM;
    if (pm === undefined) {
      // 未加载图片：绘制居中引导文案
      ctx.fillStyle = '#9A9A9A';
      ctx.font = '15vp sans-serif';
      ctx.textAlign = 'center';
      ctx.textBaseline = 'middle';
      ctx.fillText('点击「打开」选择图片开始编辑', this.vpW / 2, this.vpH / 2);
      return;
    }
    const rad: number = this.normRot() * Math.PI / 180;
    const s: number = this.scale();
    const r: RectD = this.state.imgRect;
    ctx.save();
    // 变换链（与 screenToImage / imageToScreen 的推导互逆）：
    // 视口中心 + 平移 → 翻转 → 旋转 → 缩放
    ctx.translate(this.vpW / 2 + this.panX, this.vpH / 2 + this.panY);
    ctx.scale(this.fx(), this.fy());
    ctx.rotate(rad);
    ctx.scale(s, s);
    // 裁剪到当前图片显示区域，隐藏裁剪掉的像素
    ctx.beginPath();
    ctx.rect(-r.w / 2, -r.h / 2, r.w, r.h);
    ctx.clip();
    const pmInfo: image.ImageInfo = pm.getImageInfoSync();
    // 像素图按图像绝对坐标铺放（imgRect 是完整像素图的可见窗口）
    ctx.drawImage(pm, -r.w / 2 - r.x, -r.h / 2 - r.y, pmInfo.size.width, pmInfo.size.height);
    // 平移到图像坐标系原点，使覆盖物可直接使用图像绝对坐标绘制
    ctx.translate(-r.w / 2 - r.x, -r.h / 2 - r.y);
    for (let i: number = 0; i < this.state.overlays.length; i++) {
      this.drawOverlay(ctx, this.state.overlays[i], 'vp');
    }
    if (this.activeOverlay !== undefined) {
      this.drawOverlay(ctx, this.activeOverlay, 'vp');
    }
    // 协同：绘制远端成员正在绘制的草稿（图像坐标层，随图片变换）
    if (this.remoteUsers.size > 0) {
      this.remoteUsers.forEach((rp: RemotePresence): void => {
        const d: OverlayObject | undefined = rp.draftOv;
        if (d !== undefined) {
          this.drawOverlay(ctx, d, 'vp');
        }
      });
    }
    ctx.restore();
    // 裁剪模式：叠加遮罩与手柄（屏幕坐标层）
    if (this.tool === ToolKind.CROP) {
      this.drawCropOverlay(ctx);
    }
    // 橡皮擦除中：绘制跟随触点的圆形光标
    if (this.lastErasePos !== undefined) {
      ctx.beginPath();
      ctx.arc(this.lastErasePos.x, this.lastErasePos.y, this.eraserRadius, 0, Math.PI * 2);
      ctx.strokeStyle = '#FFFFFF';
      ctx.lineWidth = 1.5;
      ctx.stroke();
    }
    // 协同：绘制远端成员光标 / 名签 / 输入提示（屏幕坐标层）
    if (this.remoteUsers.size > 0) {
      this.drawRemotePresence(ctx);
    }
  }

  /**
   * 在屏幕画布上绘制单个覆盖物。
   *
   * 各类型绘制要点：
   * - 笔迹：多点采用二次贝塞尔平滑（相邻点中点连线），单点退化为实心圆点；
   * - 圆形：半径取外接矩形宽高较小值的一半；
   * - 文字：加粗绘制，完成后缓存实测宽度（measuredWidth）供包围盒计算；
   * - 水印：沿铺贴区域对角线长度按固定行列间距网格平铺，相邻行错位半个
   *   间距，每个水印单元倾斜 -30° 绘制。
   *
   * @param ctx  渲染上下文
   * @param ov   覆盖物
   * @param unit 字号单位字符串（屏幕画布传 'vp'，与 Canvas 坐标单位一致）
   */
  private drawOverlay(ctx: CanvasRenderingContext2D, ov: OverlayObject, unit: string): void {
    ctx.save();
    ctx.globalAlpha = ov.opacity;
    ctx.lineWidth = ov.strokeWidth;
    ctx.strokeStyle = ov.color;
    ctx.fillStyle = ov.color;
    ctx.lineCap = 'round';
    ctx.lineJoin = 'round';
    if (ov.kind === OverlayKind.STROKE) {
      const pts: Pt[] = ov.pts;
      if (pts.length === 1) {
        // 单点笔迹：退化为实心圆点
        ctx.beginPath();
        ctx.arc(pts[0].x, pts[0].y, Math.max(1, ov.strokeWidth / 2), 0, Math.PI * 2);
        ctx.fill();
      } else {
        // 多点笔迹：以相邻点中点为控制点的二次贝塞尔平滑
        ctx.beginPath();
        ctx.moveTo(pts[0].x, pts[0].y);
        for (let i: number = 1; i < pts.length - 1; i++) {
          const mx: number = (pts[i].x + pts[i + 1].x) / 2;
          const my: number = (pts[i].y + pts[i + 1].y) / 2;
          ctx.quadraticCurveTo(pts[i].x, pts[i].y, mx, my);
        }
        ctx.lineTo(pts[pts.length - 1].x, pts[pts.length - 1].y);
        ctx.stroke();
      }
    } else if (ov.kind === OverlayKind.LINE) {
      ctx.beginPath();
      ctx.moveTo(ov.x1, ov.y1);
      ctx.lineTo(ov.x2, ov.y2);
      ctx.stroke();
    } else if (ov.kind === OverlayKind.RECT) {
      ctx.beginPath();
      ctx.rect(Math.min(ov.x1, ov.x2), Math.min(ov.y1, ov.y2), Math.abs(ov.x2 - ov.x1), Math.abs(ov.y2 - ov.y1));
      ctx.stroke();
    } else if (ov.kind === OverlayKind.CIRCLE) {
      const cx: number = (ov.x1 + ov.x2) / 2;
      const cy: number = (ov.y1 + ov.y2) / 2;
      const rad2: number = Math.max(0.5, Math.min(Math.abs(ov.x2 - ov.x1), Math.abs(ov.y2 - ov.y1)) / 2);
      ctx.beginPath();
      ctx.arc(cx, cy, rad2, 0, Math.PI * 2);
      ctx.stroke();
    } else if (ov.kind === OverlayKind.ELLIPSE) {
      const cx: number = (ov.x1 + ov.x2) / 2;
      const cy: number = (ov.y1 + ov.y2) / 2;
      ctx.beginPath();
      ctx.ellipse(cx, cy, Math.max(0.5, Math.abs(ov.x2 - ov.x1) / 2), Math.max(0.5, Math.abs(ov.y2 - ov.y1) / 2), 0, 0, Math.PI * 2);
      ctx.stroke();
    } else if (ov.kind === OverlayKind.DOT) {
      ctx.beginPath();
      ctx.arc(ov.x1, ov.y1, Math.max(ov.strokeWidth / 2, 2), 0, Math.PI * 2);
      ctx.fill();
    } else if (ov.kind === OverlayKind.TEXT) {
      ctx.font = 'bold ' + ov.fontSize + unit + ' sans-serif';
      ctx.textAlign = 'left';
      ctx.textBaseline = 'middle';
      ctx.fillText(ov.text, ov.x1, ov.y1);
      // 缓存实测宽度，供包围盒计算与橡皮命中检测使用
      ov.measuredWidth = ctx.measureText(ov.text).width;
    } else if (ov.kind === OverlayKind.WATERMARK) {
      const cx: number = (ov.x1 + ov.x2) / 2;
      const cy: number = (ov.y1 + ov.y2) / 2;
      const w: number = ov.x2 - ov.x1;
      const h: number = (ov.y2 - ov.y1);
      // 以铺贴区域对角线长度确定平铺范围，保证旋转视角下依然覆盖全图
      const diag: number = Math.sqrt(w * w + h * h);
      const gapY: number = ov.fontSize * 3.2;
      const gapX: number = ov.fontSize * 5;
      ctx.font = ov.fontSize + unit + ' sans-serif';
      ctx.textAlign = 'center';
      ctx.textBaseline = 'middle';
      const rows: number = Math.ceil(diag / gapY) + 1;
      for (let row: number = 0; row <= rows; row++) {
        // 相邻行错位半个间距，形成砖砌式平铺
        const stagger: number = row % 2 === 0 ? 0 : gapX / 2;
        const ty: number = -diag / 2 + row * gapY;
        for (let tx: number = -diag / 2 - gapX; tx <= diag / 2 + gapX; tx += gapX) {
          ctx.save();
          ctx.translate(cx + tx + stagger, cy + ty);
          // 每个水印单元倾斜 -30°
          ctx.rotate(-Math.PI / 6);
          ctx.fillText(ov.text, 0, 0);
          ctx.restore();
        }
      }
    }
    ctx.restore();
  }

  /**
   * 绘制裁剪模式的屏幕叠加层。
   *
   * 包含：四分遮罩（框外半透明黑）、白色边框与四个角点手柄。
   *
   * @param ctx 页面画布的 2D 渲染上下文
   */
  private drawCropOverlay(ctx: CanvasRenderingContext2D): void {
    const cr: RectD = this.cropRect;
    ctx.save();
    // 四块矩形覆盖框外区域，形成半透明遮罩
    ctx.fillStyle = 'rgba(0,0,0,0.55)';
    ctx.fillRect(0, 0, this.vpW, cr.y);
    ctx.fillRect(0, cr.y, cr.x, cr.h);
    ctx.fillRect(cr.x + cr.w, cr.y, this.vpW - cr.x - cr.w, cr.h);
    ctx.fillRect(0, cr.y + cr.h, this.vpW, this.vpH - cr.y - cr.h);
    // 裁剪框边框
    ctx.strokeStyle = '#FFFFFF';
    ctx.lineWidth = 1.5;
    ctx.strokeRect(cr.x, cr.y, cr.w, cr.h);
    // 四个角点手柄（正方形，边长 2 × 7vp）
    ctx.fillStyle = '#FFFFFF';
    const hs: number = 7;
    ctx.fillRect(cr.x - hs, cr.y - hs, hs * 2, hs * 2);
    ctx.fillRect(cr.x + cr.w - hs, cr.y - hs, hs * 2, hs * 2);
    ctx.fillRect(cr.x - hs, cr.y + cr.h - hs, hs * 2, hs * 2);
    ctx.fillRect(cr.x + cr.w - hs, cr.y + cr.h - hs, hs * 2, hs * 2);
    ctx.restore();
  }

  /**
   * 按当前编辑状态渲染导出用像素图。
   *
   * 使用离屏画布（PX 单位）以图像分辨率重绘，变换链与屏幕绘制一致，
   * 但不包含裁剪遮罩、橡皮光标与未提交的活动覆盖物；
   * 旋转角为 90° 奇数倍时输出宽高互换。
   *
   * @returns 导出用像素图（已包含旋转、翻转、调节与全部已提交覆盖物）
   * @throws Error 未加载图片时抛出
   */
  async renderExportPM(): Promise<image.PixelMap> {
    const pm: image.PixelMap | undefined = this.workPM;
    if (pm === undefined) {
      throw new Error('未加载图片');
    }
    const rotN: number = this.normRot();
    const rad: number = rotN * Math.PI / 180;
    const swap: boolean = rotN % 180 !== 0;
    const r: RectD = this.state.imgRect;
    // 输出尺寸随旋转角交换宽高
    const outW: number = swap ? r.h : r.w;
    const outH: number = swap ? r.w : r.h;
    const oc: OffscreenCanvas = new OffscreenCanvas(outW, outH, LengthMetricsUnit.PX);
    const octx: OffscreenCanvasRenderingContext2D = oc.getContext('2d', this.exportSettings);
    octx.save();
    // 与 draw() 相同的变换链：居中 → 翻转 → 旋转
    octx.translate(outW / 2, outH / 2);
    octx.scale(this.fx(), this.fy());
    octx.rotate(rad);
    octx.beginPath();
    octx.rect(-r.w / 2, -r.h / 2, r.w, r.h);
    octx.clip();
    octx.drawImage(pm, -r.w / 2 - r.x, -r.h / 2 - r.y);
    octx.translate(-r.w / 2 - r.x, -r.h / 2 - r.y);
    for (let i: number = 0; i < this.state.overlays.length; i++) {
      this.drawOverlayOff(octx, this.state.overlays[i]);
    }
    octx.restore();
    const outPM: image.PixelMap = await octx.getPixelMap(0, 0, outW, outH);
    return outPM;
  }

  /**
   * 在离屏画布上绘制单个覆盖物（导出用）。
   *
   * 绘制逻辑与 drawOverlay 完全一致，仅字号单位固定为 px
   * （离屏画布使用 LengthMetricsUnit.PX）。
   *
   * @param octx 离屏画布渲染上下文
   * @param ov   覆盖物
   */
  private drawOverlayOff(octx: OffscreenCanvasRenderingContext2D, ov: OverlayObject): void {
    octx.save();
    octx.globalAlpha = ov.opacity;
    octx.lineWidth = ov.strokeWidth;
    octx.strokeStyle = ov.color;
    octx.fillStyle = ov.color;
    octx.lineCap = 'round';
    octx.lineJoin = 'round';
    if (ov.kind === OverlayKind.STROKE) {
      const pts: Pt[] = ov.pts;
      if (pts.length === 1) {
        // 单点笔迹：退化为实心圆点
        octx.beginPath();
        octx.arc(pts[0].x, pts[0].y, Math.max(1, ov.strokeWidth / 2), 0, Math.PI * 2);
        octx.fill();
      } else {
        // 多点笔迹：二次贝塞尔平滑
        octx.beginPath();
        octx.moveTo(pts[0].x, pts[0].y);
        for (let i: number = 1; i < pts.length - 1; i++) {
          const mx: number = (pts[i].x + pts[i + 1].x) / 2;
          const my: number = (pts[i].y + pts[i + 1].y) / 2;
          octx.quadraticCurveTo(pts[i].x, pts[i].y, mx, my);
        }
        octx.lineTo(pts[pts.length - 1].x, pts[pts.length - 1].y);
        octx.stroke();
      }
    } else if (ov.kind === OverlayKind.LINE) {
      octx.beginPath();
      octx.moveTo(ov.x1, ov.y1);
      octx.lineTo(ov.x2, ov.y2);
      octx.stroke();
    } else if (ov.kind === OverlayKind.RECT) {
      octx.beginPath();
      octx.rect(Math.min(ov.x1, ov.x2), Math.min(ov.y1, ov.y2), Math.abs(ov.x2 - ov.x1), Math.abs(ov.y2 - ov.y1));
      octx.stroke();
    } else if (ov.kind === OverlayKind.CIRCLE) {
      const cx: number = (ov.x1 + ov.x2) / 2;
      const cy: number = (ov.y1 + ov.y2) / 2;
      const rad2: number = Math.max(0.5, Math.min(Math.abs(ov.x2 - ov.x1), Math.abs(ov.y2 - ov.y1)) / 2);
      octx.beginPath();
      octx.arc(cx, cy, rad2, 0, Math.PI * 2);
      octx.stroke();
    } else if (ov.kind === OverlayKind.ELLIPSE) {
      const cx: number = (ov.x1 + ov.x2) / 2;
      const cy: number = (ov.y1 + ov.y2) / 2;
      octx.beginPath();
      octx.ellipse(cx, cy, Math.max(0.5, Math.abs(ov.x2 - ov.x1) / 2), Math.max(0.5, Math.abs(ov.y2 - ov.y1) / 2), 0, 0, Math.PI * 2);
      octx.stroke();
    } else if (ov.kind === OverlayKind.DOT) {
      octx.beginPath();
      octx.arc(ov.x1, ov.y1, Math.max(ov.strokeWidth / 2, 2), 0, Math.PI * 2);
      octx.fill();
    } else if (ov.kind === OverlayKind.TEXT) {
      octx.font = 'bold ' + ov.fontSize + 'px sans-serif';
      octx.textAlign = 'left';
      octx.textBaseline = 'middle';
      octx.fillText(ov.text, ov.x1, ov.y1);
      // 缓存实测宽度，供包围盒计算使用
      ov.measuredWidth = octx.measureText(ov.text).width;
    } else if (ov.kind === OverlayKind.WATERMARK) {
      const cx: number = (ov.x1 + ov.x2) / 2;
      const cy: number = (ov.y1 + ov.y2) / 2;
      const w: number = ov.x2 - ov.x1;
      const h: number = ov.y2 - ov.y1;
      const diag: number = Math.sqrt(w * w + h * h);
      const gapY: number = ov.fontSize * 3.2;
      const gapX: number = ov.fontSize * 5;
      octx.font = ov.fontSize + 'px sans-serif';
      octx.textAlign = 'center';
      octx.textBaseline = 'middle';
      const rows: number = Math.ceil(diag / gapY) + 1;
      for (let row: number = 0; row <= rows; row++) {
        // 相邻行错位半个间距，形成砖砌式平铺
        const stagger: number = row % 2 === 0 ? 0 : gapX / 2;
        const ty: number = -diag / 2 + row * gapY;
        for (let tx: number = -diag / 2 - gapX; tx <= diag / 2 + gapX; tx += gapX) {
          octx.save();
          octx.translate(cx + tx + stagger, cy + ty);
          // 每个水印单元倾斜 -30°
          octx.rotate(-Math.PI / 6);
          octx.fillText(ov.text, 0, 0);
          octx.restore();
        }
      }
    }
    octx.restore();
  }
}
