/**
 * @file Index.ets
 * @brief 鸿绘图片编辑器主页面
 *
 * 主页面为单屏深色布局，自上而下依次为：
 * 1. 顶栏：应用标题、「分享」「协同」「打开」按钮、系统保存安全按钮（SaveButton）；
 * 2. 协作者条：协同模式下展示房间 IP 与成员列表（彩色昵称胶囊）；
 * 3. 画布区：Canvas 组件，渲染引擎输出并接收触摸事件
 *    （协同模式叠加远端光标 / 草稿 / 输入状态）；
 * 4. 状态栏：缩放百分比、操作提示文案、忙态加载指示器；
 * 5. 参数面板：随当前工具动态切换（画笔 / 橡皮 / 文字 / 裁剪 / 调节）；
 * 6. 操作条：撤销、重做、旋转 90°、水平翻转、垂直翻转、水印、适应屏幕；
 * 7. 工具条：选择、画笔、橡皮、直线、矩形、圆形、椭圆、圆点、
 *    文字、裁剪、调节。
 *
 * 页面持有唯一的 EditorEngine 实例，自身只负责：
 * - 引擎状态到页面 @State 的镜像同步（syncUi）；
 * - 工具与参数面板的展示与交互；
 * - 图片的打开（PhotoViewPicker）与保存（图库资产 + ImagePacker）；
 * - 协同会话（CollabSession）的创建 / 加入 / 退出与协作者条展示；
 * - 一键分享（ShareHelper 拉起系统分享面板）。
 *
 * @author 鸿绘开发团队
 * @date 2026-11-17
 */

import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { image } from '@kit.ImageKit';
import { fileIo } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { EditorEngine } from '../model/EditorEngine';
import { COLOR_PALETTE, ToolKind } from '../model/EditorTypes';
import { CollabSession } from '../collab/CollabSession';
import { DEFAULT_COLLAB_PORT, RoomMember, memberColor } from '../collab/CollabTypes';
import { ShareHelper } from '../util/ShareHelper';

/** hilog 日志 domain。 */
const HH_DOMAIN: number = 0x0A01;
/** hilog 日志 tag。 */
const HH_TAG: string = 'HongHui';

/**
 * 顶栏操作条按钮命令枚举。
 *
 * 将操作条按钮语义映射到对应处理方法（runOp），
 * 便于 OpButton 通用按钮以参数化方式复用。
 */
enum OpCmd {
  /** 撤销上一步编辑（对应 doUndo）。 */
  UNDO,
  /** 重做按钮命令（当前实现对应 doRedo，实际执行恢复初始状态）。 */
  REDO,
  /** 图片顺时针旋转 90°（对应 doRotate）。 */
  ROTATE,
  /** 水平翻转（对应 doFlipH）。 */
  FLIP_H,
  /** 垂直翻转（对应 doFlipV）。 */
  FLIP_V,
  /** 添加全图平铺水印（对应 doWatermark）。 */
  WATERMARK,
  /** 图片适应屏幕（对应 doFit）。 */
  FIT
}

/**
 * 文字输入自定义对话框。
 *
 * 在文字工具（ToolKind.TEXT）点击画布后弹出，用于输入覆盖文字内容。
 * 通过 CustomDialogController 驱动，结果经 onConfirm / onCancel 回调返回宿主。
 *
 * 交互约定：
 * - 「确定」：输入内容去除首尾空白后非空则回调 onConfirm，否则视为取消；
 * - 「取消」按钮：回调 onCancel 并关闭对话框；
 * - 对话框因点击遮罩、返回键等途径销毁时：aboutToDisappear 兜底回调 onCancel，
 *   保证宿主总能清理引擎的待输入位置（clearPendingText）。
 * 注意：显式取消路径下 onCancel 可能被调用两次（按钮 + 销毁兜底），
 * 回调方需保证幂等。
 *
 * @example
 * // 宿主侧用法（由 CustomDialogController.builder 包装）
 * TextInputDialog({
 *   onConfirm: (t: string): void => { this.engine.addText(t); },
 *   onCancel: (): void => { this.engine.clearPendingText(); }
 * })
 */
@CustomDialog
struct TextInputDialog {
  /** 对话框控制器，由 CustomDialogController 机制注入，用于关闭自身。 */
  controller?: CustomDialogController;
  /** 输入框当前内容。 */
  @State inputText: string = '';
  /** 确认回调：参数为去除首尾空白后的非空文字。 */
  onConfirm: (text: string) => void = (text: string) => {};
  /** 取消回调：无论何种途径关闭对话框最终都会被调用。 */
  onCancel: () => void = () => {};

  /** 组件销毁生命周期：兜底触发取消回调，确保宿主清理待输入状态。 */
  aboutToDisappear(): void {
    this.onCancel();
  }

  /** 构建对话框内容：标题、单行输入框与取消 / 确定按钮。 */
  build() {
    Column({ space: 16 }) {
      Text('添加文字')
        .fontSize(17)
        .fontWeight(FontWeight.Bold)
      TextInput({ placeholder: '请输入文字内容', text: this.inputText })
        .height(44)
        .onChange((v: string) => {
          this.inputText = v;
        })
      Row({ space: 12 }) {
        Button('取消')
          .layoutWeight(1)
          .fontSize(14)
          .backgroundColor('#3A3A3A')
          .fontColor('#FFFFFF')
          .onClick(() => {
            this.onCancel();
            this.controller?.close();
          })
        Button('确定')
          .layoutWeight(1)
          .fontSize(14)
          .backgroundColor('#0F82FF')
          .fontColor('#FFFFFF')
          .onClick(() => {
            // 去除首尾空白；非空才确认，否则按取消处理
            const t: string = this.inputText.trim();
            if (t.length > 0) {
              this.onConfirm(t);
            } else {
              this.onCancel();
            }
            this.controller?.close();
          })
      }
      .width('100%')
    }
    .padding(20)
    .width('86%')
  }
}

/**
 * 多人协同配置自定义对话框。
 *
 * 由顶栏「协同」按钮打开，用于选择创建房间（房主）或加入房间（成员）：
 * - 昵称输入：留空时由宿主回退为默认昵称；
 * - 模式切换：创建房间 / 加入房间二选一（选中项蓝底高亮）；
 * - 加入模式额外提供房主 IP 输入框。
 * 确认后回调 onStart 并即时关闭，实际连接由宿主异步执行。
 */
@CustomDialog
struct CollabDialog {
  /** 对话框控制器，由 CustomDialogController 机制注入，用于关闭自身。 */
  controller?: CustomDialogController;
  /** 昵称输入内容。 */
  @State nickName: string = '';
  /** 是否加入模式（false = 创建房间）。 */
  @State joinMode: boolean = false;
  /** 房主 IP 输入内容（加入模式）。 */
  @State hostIp: string = '';
  /** 确认回调：昵称、是否加入模式、房主 IP。 */
  onStart: (name: string, join: boolean, ip: string) => void =
    (name: string, join: boolean, ip: string) => {};

  /** 构建对话框内容：昵称、模式切换、条件 IP 输入与取消 / 确认按钮。 */
  build() {
    Column({ space: 14 }) {
      Text('多人协同编辑')
        .fontSize(17)
        .fontWeight(FontWeight.Bold)
      TextInput({ placeholder: '你的昵称', text: this.nickName })
        .height(42)
        .onChange((v: string) => {
          this.nickName = v;
        })
      Row({ space: 10 }) {
        Button('创建房间')
          .layoutWeight(1)
          .fontSize(14)
          .backgroundColor(this.joinMode ? '#3A3A3A' : '#0F82FF')
          .fontColor('#FFFFFF')
          .onClick(() => {
            this.joinMode = false;
          })
        Button('加入房间')
          .layoutWeight(1)
          .fontSize(14)
          .backgroundColor(this.joinMode ? '#0F82FF' : '#3A3A3A')
          .fontColor('#FFFFFF')
          .onClick(() => {
            this.joinMode = true;
          })
      }
      .width('100%')
      if (this.joinMode) {
        TextInput({ placeholder: '房主 IP（如 192.168.1.100）', text: this.hostIp })
          .height(42)
          .onChange((v: string) => {
            this.hostIp = v;
          })
        Text('真机需与房主同一 Wi-Fi；DevEco 模拟器间需先在宿主机对建房模拟器执行 hdc fport tcp:8899 tcp:8899，IP 填 10.0.2.2')
          .fontSize(11)
          .fontColor('#999999')
      } else {
        Text('创建后把本机 IP 告诉同伴，同一 Wi-Fi 或热点下即可加入')
          .fontSize(12)
          .fontColor('#999999')
        Text('模拟器联调：宿主机对建房模拟器执行 hdc fport tcp:8899 tcp:8899 后，成员 IP 填 10.0.2.2 加入')
          .fontSize(11)
          .fontColor('#999999')
      }
      Row({ space: 12 }) {
        Button('取消')
          .layoutWeight(1)
          .fontSize(14)
          .backgroundColor('#3A3A3A')
          .fontColor('#FFFFFF')
          .onClick(() => {
            this.controller?.close();
          })
        Button(this.joinMode ? '加入' : '创建')
          .layoutWeight(1)
          .fontSize(14)
          .backgroundColor('#0F82FF')
          .fontColor('#FFFFFF')
          .onClick(() => {
            this.onStart(this.nickName, this.joinMode, this.hostIp);
            this.controller?.close();
          })
      }
      .width('100%')
    }
    .padding(20)
    .width('86%')
  }
}

/**
 * 鸿绘主页面。
 *
 * 页面使用 V1 状态管理（@Component + @State），引擎状态通过
 * syncUi 手动镜像到页面状态；engine 的 onDirty 回调负责画布重绘，
 * onRequestText 回调负责弹出文字输入对话框。
 *
 * @example
 * // 页面与引擎的典型交互（内部实现摘录）
 * await this.engine.loadImage(uri);   // 打开图片
 * this.engine.tool = ToolKind.BRUSH;  // 切换工具
 * this.engine.draw(this.ctx);         // 重绘画布
 */
@Entry
@Component
struct Index {
  /** 画布渲染上下文设置（开启抗锯齿）。 */
  private settings: RenderingContextSettings = new RenderingContextSettings(true);
  /** 画布 2D 渲染上下文，引擎绘制目标。 */
  private ctx: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.settings);
  /** 图片编辑引擎实例。 */
  private engine: EditorEngine = new EditorEngine();
  /** 文字输入对话框控制器（文字工具点击画布后打开）。 */
  private textDialog: CustomDialogController = new CustomDialogController({
    builder: TextInputDialog({
      onConfirm: (t: string): void => {
        this.engine.addText(t);
        this.syncUi();
      },
      onCancel: (): void => {
        this.engine.clearPendingText();
      }
    }),
    autoCancel: true
  });
  /** 多人协同会话实例。 */
  private collab: CollabSession = new CollabSession();
  /** 协同配置对话框控制器（顶栏「协同」按钮打开）。 */
  private collabDialog: CustomDialogController = new CustomDialogController({
    builder: CollabDialog({
      onStart: (name: string, join: boolean, ip: string): void => {
        this.startOrJoinCollab(name, join, ip);
      }
    }),
    autoCancel: true
  });

  // ---------------- 页面状态（引擎状态的 UI 镜像） ----------------

  /** 当前选中的工具（与 engine.tool 保持同步）。 */
  @State uiTool: ToolKind = ToolKind.NONE;
  /** 是否已加载图片。 */
  @State hasImage: boolean = false;
  /** 是否可撤销（镜像 engine.canUndo）。 */
  @State canUndo: boolean = false;
  /** 是否可重做（镜像 engine.canRedo）。 */
  @State canRedo: boolean = false;
  /** 异步操作进行中（加载 / 导出 / 撤销等），期间禁用交互。 */
  @State busy: boolean = false;
  /** 缩放百分比文本，如 "100%"。 */
  @State zoomPct: string = '100%';
  /** 状态栏提示文案。 */
  @State hintMsg: string = '先打开一张图片';
  /** 当前绘制颜色（#RRGGBB）。 */
  @State drawColor: string = '#FF4D4F';
  /** 画笔 / 图形描边粗细（1-40）。 */
  @State strokeWidth: number = 6;
  /** 绘制不透明度百分比（10-100）。 */
  @State opacityPct: number = 100;
  /** 橡皮大小（6-80）。 */
  @State eraserSize: number = 24;
  /** 文字字号（12-96）。 */
  @State textSize: number = 36;
  /** 亮度调节滑杆值（-100 ~ 100）。 */
  @State adjustBrightness: number = 0;
  /** 对比度调节滑杆值（-100 ~ 100）。 */
  @State adjustContrast: number = 0;
  /** 协同会话是否进行中。 */
  @State collabActive: boolean = false;
  /** 本机是否房主（决定协作者条展示本机 IP 还是房主 IP）。 */
  @State collabIsHost: boolean = false;
  /** 房间 IP（房主侧为本机 IP，成员侧为房主 IP）。 */
  @State collabIp: string = '';
  /** 协同成员表镜像（含自身，驱动协作者条）。 */
  @State collabMembers: RoomMember[] = [];

  /** 页面 aboutToAppear 生命周期：接通引擎回调。 */
  aboutToAppear(): void {
    // 引擎状态变化 → 重绘画布
    this.engine.onDirty = (): void => {
      this.engine.draw(this.ctx);
    };
    // 文字工具请求输入 → 打开文字对话框
    this.engine.onRequestText = (): void => {
      this.textDialog.open();
    };
    // 协同成员表变化 → 刷新协作者条
    this.collab.onMembersChanged = (members: RoomMember[]): void => {
      this.collabMembers = members;
    };
    // 协同事件提示（加入 / 离开 / 网络错误） → Toast
    this.collab.onStatus = (msg: string): void => {
      this.toast(msg);
    };
    // 协同被动结束（房主结束 / 连接断开） → 清理页面协同状态
    this.collab.onClosed = (reason: string): void => {
      this.collabActive = false;
      this.collabIsHost = false;
      this.collabIp = '';
      this.collabMembers = [];
      this.hintMsg = '已退出协同编辑';
      this.syncUi();
      this.toast(reason);
    };
  }

  /** 页面销毁生命周期：退出协同会话，释放网络与定时器资源。 */
  aboutToDisappear(): void {
    this.collab.leave();
  }

  /**
   * 将画布实际尺寸同步给引擎并触发重绘。
   *
   * 由画布 onReady 与 onAreaChange（尺寸变化）调用；
   * 画布尺寸非法（≤ 0）时由引擎内部忽略。
   */
  private syncViewport(): void {
    const w: number = this.ctx.width;
    const h: number = this.ctx.height;
    if (w > 0 && h > 0) {
      this.engine.setViewport(w, h);
      this.engine.draw(this.ctx);
    }
  }

  /**
   * 将引擎状态镜像到页面 @State 并重绘画布。
   *
   * 任何编辑操作（打开、撤销、旋转、工具切换等）后调用，
   * 保证按钮可用态、缩放百分比与调节滑杆显示与引擎一致。
   */
  private syncUi(): void {
    this.hasImage = this.engine.hasImage();
    this.canUndo = this.engine.canUndo();
    this.canRedo = this.engine.canRedo();
    this.zoomPct = this.engine.getZoomPercent();
    this.adjustBrightness = this.engine.getBrightness();
    this.adjustContrast = this.engine.getContrast();
    this.engine.draw(this.ctx);
  }

  /**
   * 显示轻提示（Toast）。
   *
   * @param msg 提示文案，显示时长 2500ms
   */
  private toast(msg: string): void {
    this.getUIContext().getPromptAction().showToast({ message: msg, duration: 2500 });
  }

  /**
   * 获取指定工具的操作提示文案。
   *
   * @param t 工具类型
   * @returns 状态栏提示文案；未知工具返回空字符串
   */
  private hintFor(t: ToolKind): string {
    if (t === ToolKind.NONE) {
      return '单指拖动平移画面，双指缩放';
    }
    if (t === ToolKind.BRUSH) {
      return '拖动手指绘制线条';
    }
    if (t === ToolKind.ERASER) {
      return '划过已绘制内容将其擦除（不影响原图）';
    }
    if (t === ToolKind.LINE) {
      return '拖动绘制直线';
    }
    if (t === ToolKind.RECT) {
      return '拖动绘制矩形';
    }
    if (t === ToolKind.CIRCLE) {
      return '拖动绘制圆';
    }
    if (t === ToolKind.ELLIPSE) {
      return '拖动绘制椭圆';
    }
    if (t === ToolKind.DOT) {
      return '点击画布添加圆点';
    }
    if (t === ToolKind.TEXT) {
      return '点击画布位置添加文字';
    }
    if (t === ToolKind.CROP) {
      return '拖动边角与内部调整裁剪区域';
    }
    if (t === ToolKind.ADJUST) {
      return '拖动滑杆后松开，应用亮度与对比度';
    }
    return '';
  }

  /**
   * 切换编辑工具。
   *
   * 未加载图片或异步操作进行中时忽略；
   * 离开裁剪模式时自动取消引擎裁剪态，进入裁剪模式时初始化裁剪框；
   * 同步更新页面与引擎的工具状态、提示文案并重绘。
   *
   * @param t 目标工具
   */
  private selectTool(t: ToolKind): void {
    if (!this.hasImage || this.busy) {
      return;
    }
    // 从裁剪模式切换到其他工具：取消未确认的裁剪
    if (this.uiTool === ToolKind.CROP && t !== ToolKind.CROP) {
      this.engine.cancelCrop();
    }
    // 进入裁剪模式：初始化默认裁剪框
    if (t === ToolKind.CROP) {
      this.engine.enterCropMode();
    }
    this.uiTool = t;
    this.engine.tool = t;
    this.hintMsg = this.hintFor(t);
    this.engine.draw(this.ctx);
  }

  /**
   * 打开图片：拉起系统图库选择器并加载所选图片。
   *
   * 处理流程：
   * 1. PhotoViewPicker 选择单张图片（用户取消则直接返回）；
   * 2. 引擎异步加载图片（解码期间置 busy 并提示加载中）；
   * 3. 加载成功后重置工具为浏览模式并同步 UI。
   * 失败时更新提示文案并弹出 Toast。
   */
  private async doOpen(): Promise<void> {
    if (this.busy) {
      return;
    }
    // 协同进行中禁止换图：避免两端画布内容分叉
    if (this.collabActive) {
      this.toast('协同中请先退出协同再打开新图片');
      return;
    }
    try {
      const picker: photoAccessHelper.PhotoViewPicker = new photoAccessHelper.PhotoViewPicker();
      const opt: photoAccessHelper.PhotoSelectOptions = new photoAccessHelper.PhotoSelectOptions();
      opt.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      opt.maxSelectNumber = 1;
      hilog.info(HH_DOMAIN, HH_TAG, 'doOpen: calling picker.select');
      const res: photoAccessHelper.PhotoSelectResult = await picker.select(opt);
      hilog.info(HH_DOMAIN, HH_TAG, 'doOpen: select returned, count=%{public}d', res.photoUris.length);
      if (res.photoUris.length === 0) {
        return;
      }
      this.busy = true;
      this.hintMsg = '正在加载图片...';
      await this.engine.loadImage(res.photoUris[0]);
      this.uiTool = ToolKind.NONE;
      this.engine.tool = ToolKind.NONE;
      this.hintMsg = this.hintFor(ToolKind.NONE);
      this.syncUi();
    } catch (error) {
      const err: BusinessError = error as BusinessError;
      hilog.error(HH_DOMAIN, HH_TAG, 'doOpen failed, code=%{public}d, name=%{public}s, msg=%{public}s',
        err.code, err.name, err.message);
      this.hintMsg = '图片加载失败';
      this.toast('打开图片失败：' + err.message);
    } finally {
      this.busy = false;
    }
  }

  /**
   * 撤销上一步编辑（异步：撤销后可能需补做亮度 / 对比度像素处理）。
   */
  private async doUndo(): Promise<void> {
    if (this.busy || !this.engine.canUndo()) {
      return;
    }
    this.busy = true;
    await this.engine.undo();
    this.busy = false;
    this.syncUi();
  }

  /**
   * 「重做」按钮处理。
   *
   * 注意：当前实现调用 engine.resetToInitial()，实际效果为
   * 将图片恢复到加载时的初始状态（清空全部编辑并提交历史），
   * 并非引擎的 redo() 撤销重做。
   */
  private async doRedo(): Promise<void> {
    if (!this.hasImage || this.busy) {
      return;
    }
    this.busy = true;
    // 恢复初始状态前先退出裁剪模式
    if (this.uiTool === ToolKind.CROP) {
      this.uiTool = ToolKind.NONE;
      this.engine.tool = ToolKind.NONE;
      this.hintMsg = this.hintFor(ToolKind.NONE);
    }
    await this.engine.resetToInitial();
    this.busy = false;
    this.syncUi();
  }

  /** 添加全图平铺水印并同步 UI。 */
  private doWatermark(): void {
    if (!this.hasImage || this.busy) {
      return;
    }
    this.engine.addWatermark();
    this.syncUi();
  }

  /** 图片顺时针旋转 90° 并同步 UI。 */
  private doRotate(): void {
    if (!this.hasImage || this.busy) {
      return;
    }
    this.engine.rotate90();
    this.syncUi();
  }

  /** 水平翻转并同步 UI。 */
  private doFlipH(): void {
    if (!this.hasImage || this.busy) {
      return;
    }
    this.engine.flipH();
    this.syncUi();
  }

  /** 垂直翻转并同步 UI。 */
  private doFlipV(): void {
    if (!this.hasImage || this.busy) {
      return;
    }
    this.engine.flipV();
    this.syncUi();
  }

  /** 图片适应屏幕（重置视图变换）并同步 UI。 */
  private doFit(): void {
    if (!this.hasImage) {
      return;
    }
    this.engine.fitView();
    this.syncUi();
  }

  /**
   * 提交亮度 / 对比度调节（滑杆拖动结束或点击时调用）。
   *
   * 与引擎当前值一致时跳过，避免冗余的像素处理。
   */
  private async commitAdjust(): Promise<void> {
    if (!this.hasImage || this.busy) {
      return;
    }
    if (this.adjustBrightness === this.engine.getBrightness() && this.adjustContrast === this.engine.getContrast()) {
      return;
    }
    this.busy = true;
    await this.engine.setAdjust(this.adjustBrightness, this.adjustContrast);
    this.busy = false;
    this.syncUi();
  }

  /**
   * 重置亮度 / 对比度：滑杆归零后提交调节。
   */
  private async resetAdjust(): Promise<void> {
    if (!this.hasImage || this.busy) {
      return;
    }
    this.adjustBrightness = 0;
    this.adjustContrast = 0;
    await this.commitAdjust();
  }

  /**
   * 确认裁剪：应用裁剪框并退出裁剪模式。
   *
   * 裁剪区域过小时提示用户并保持裁剪状态。
   */
  private confirmCrop(): void {
    const ok: boolean = this.engine.applyCrop();
    if (!ok) {
      this.toast('裁剪区域太小');
      return;
    }
    this.uiTool = ToolKind.NONE;
    this.engine.tool = ToolKind.NONE;
    this.hintMsg = this.hintFor(ToolKind.NONE);
    this.syncUi();
  }

  /**
   * 取消裁剪：撤销裁剪框并回到浏览模式。
   */
  private cancelCrop(): void {
    this.engine.cancelCrop();
    this.uiTool = ToolKind.NONE;
    this.engine.tool = ToolKind.NONE;
    this.hintMsg = this.hintFor(ToolKind.NONE);
    this.engine.draw(this.ctx);
  }

  /**
   * 保存图片到系统图库。
   *
   * 处理流程：
   * 1. 引擎离屏渲染导出像素图（renderExportPM）；
   * 2. 通过 PhotoAccessHelper 在图库创建 JPEG 资产并获取其 URI；
   * 3. 以读写方式打开资产文件，ImagePacker 以 95% 质量打包写入；
   * 4. 无论成败都关闭文件句柄并释放打包器。
   *
   * 写入图库的授权由安全组件 SaveButton 提供，无需手动申请权限。
   * 失败时更新提示文案并弹出 Toast。
   */
  private async doSave(): Promise<void> {
    if (!this.hasImage || this.busy) {
      return;
    }
    this.busy = true;
    this.hintMsg = '正在导出图片...';
    try {
      hilog.info(HH_DOMAIN, HH_TAG, 'doSave start');
      const pm: image.PixelMap = await this.engine.renderExportPM();
      try {
        hilog.info(HH_DOMAIN, HH_TAG, 'export pm ok');
        const context = this.getUIContext().getHostContext();
        if (context === undefined) {
          hilog.error(HH_DOMAIN, HH_TAG, 'doSave: context undefined');
          this.toast('保存失败：无法获取上下文');
          return;
        }
        const helper: photoAccessHelper.PhotoAccessHelper = photoAccessHelper.getPhotoAccessHelper(context);
        // 在图库创建 JPEG 资产，返回可写的文件 URI
        const uri: string = await helper.createAsset(photoAccessHelper.PhotoType.IMAGE, 'jpeg');
        hilog.info(HH_DOMAIN, HH_TAG, 'createAsset ok, uri=%{public}s', uri);
        const file: fileIo.File = await fileIo.open(uri, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE);
        try {
          hilog.info(HH_DOMAIN, HH_TAG, 'open ok, fd=%{public}d', file.fd);
          const packer: image.ImagePacker = image.createImagePacker();
          try {
            await packer.packToFile(pm, file.fd, { format: 'image/jpeg', quality: 95 });
            hilog.info(HH_DOMAIN, HH_TAG, 'packToFile ok');
          } finally {
            await packer.release();
          }
        } finally {
          await fileIo.close(file);
        }
      } finally {
        await pm.release();
      }
      this.hintMsg = '已保存到图库';
      this.toast('已保存到图库');
    } catch (error) {
      const err: BusinessError = error as BusinessError;
      hilog.error(HH_DOMAIN, HH_TAG, 'doSave failed, code=%{public}d, name=%{public}s, msg=%{public}s',
        err.code, err.name, err.message);
      this.hintMsg = '保存失败';
      this.toast('保存失败：' + err.message);
    } finally {
      this.busy = false;
    }
  }

  /**
   * 拉起系统分享面板分享当前编辑结果。
   *
   * 引擎导出像素图后交由 ShareHelper 打包为 JPEG
   * 并展示系统分享面板（微信 / 微博 / 邮件等目标由用户选择）。
   */
  private async doShare(): Promise<void> {
    if (!this.hasImage || this.busy) {
      return;
    }
    this.busy = true;
    this.hintMsg = '正在准备分享...';
    try {
      // systemShare 面板要求 UIAbilityContext；getHostContext 返回通用 Context，需按官方文档收窄
      const hostCtx = this.getUIContext().getHostContext();
      if (hostCtx === undefined) {
        this.hintMsg = '分享失败';
        this.toast('分享失败：无法获取上下文');
        return;
      }
      const pm: image.PixelMap = await this.engine.renderExportPM();
      try {
        await ShareHelper.sharePixelMap(hostCtx as common.UIAbilityContext, pm, '鸿绘作品');
      } finally {
        await pm.release();
      }
      this.hintMsg = '已拉起分享面板';
    } catch (error) {
      const err: BusinessError = error as BusinessError;
      hilog.error(HH_DOMAIN, HH_TAG, 'doShare failed, code=%{public}d, msg=%{public}s', err.code, err.message);
      this.hintMsg = '分享失败';
      this.toast('分享失败：' + err.message);
    } finally {
      this.busy = false;
    }
  }

  /**
   * 创建或加入协同会话（协同对话框确认回调）。
   *
   * 昵称留空时按角色回退默认昵称；加入模式必须输入房主 IP；
   * 连接期间置 busy 防止并发操作，失败时提示原因并保持原状。
   *
   * @param name 昵称输入
   * @param join true = 加入房间，false = 创建房间
   * @param ip   房主 IP（加入模式）
   */
  private async startOrJoinCollab(name: string, join: boolean, ip: string): Promise<void> {
    const trimmedIp: string = ip.trim();
    if (join && trimmedIp.length === 0) {
      this.toast('请输入房主 IP');
      return;
    }
    const nick: string = name.trim().length > 0 ? name.trim() : (join ? '画友' : '房主');
    this.busy = true;
    this.hintMsg = join ? '正在加入协同...' : '正在创建协同...';
    try {
      if (join) {
        await this.collab.joinHost(this.engine, nick, trimmedIp, DEFAULT_COLLAB_PORT);
        this.collabIsHost = false;
        this.collabIp = trimmedIp;
      } else {
        const myIp: string = await this.collab.startHost(this.engine, nick, DEFAULT_COLLAB_PORT);
        this.collabIsHost = true;
        this.collabIp = myIp;
      }
      this.collabActive = true;
      this.hintMsg = '协同编辑中';
      this.toast(join ? '已加入协同' : '协同房间已创建，把 IP 告诉同伴吧');
      this.syncUi();
    } catch (error) {
      const err: BusinessError = error as BusinessError;
      hilog.error(HH_DOMAIN, HH_TAG, 'collab start fail: %{public}s', err.message);
      this.hintMsg = '协同连接失败';
      this.toast('协同失败：' + err.message);
      this.collabIp = '';
    } finally {
      this.busy = false;
    }
  }

  /** 主动退出协同会话并清理页面协同状态。 */
  private leaveCollab(): void {
    this.collab.leave();
    this.collabActive = false;
    this.collabIsHost = false;
    this.collabIp = '';
    this.collabMembers = [];
    this.hintMsg = '已退出协同编辑';
    this.syncUi();
  }

  /**
   * 色板行构建器。
   *
   * 渲染 COLOR_PALETTE 全部颜色圆点，选中项加粗白色描边；
   * 点击色点更新页面颜色与引擎 styleColor。
   * 由画笔面板与文字面板共用。
   */
  @Builder
  ColorSwatches() {
    Row({ space: 8 }) {
      ForEach(COLOR_PALETTE, (c: string) => {
        Text('')
          .width(24)
          .height(24)
          .borderRadius(12)
          .backgroundColor(c)
          .border({
            width: this.drawColor === c ? 3 : 1,
            color: this.drawColor === c ? '#FFFFFF' : '#555555'
          })
          .onClick(() => {
            this.drawColor = c;
            this.engine.styleColor = c;
          })
      }, (c: string) => c)
    }
    .width('100%')
  }

  /**
   * 绘制参数面板构建器。
   *
   * 画笔与图形类工具（直线 / 矩形 / 圆形 / 椭圆 / 圆点）共用，
   * 包含：色板行、描边粗细滑杆（1-40）、不透明度滑杆（10-100，步长 5）。
   */
  @Builder
  DrawPanel() {
    Column({ space: 8 }) {
      this.ColorSwatches()
      Row({ space: 6 }) {
        Text('粗细').fontSize(11).fontColor('#AAAAAA').width(36)
        Slider({ value: this.strokeWidth, min: 1, max: 40 })
          .layoutWeight(1)
          .onChange((v: number) => {
            this.strokeWidth = v;
            this.engine.styleWidth = v;
          })
        Text(this.strokeWidth.toFixed(0)).fontSize(11).fontColor('#FFFFFF').width(28)
      }
      .width('100%')
      Row({ space: 6 }) {
        Text('不透明度').fontSize(11).fontColor('#AAAAAA').width(56)
        Slider({ value: this.opacityPct, min: 10, max: 100, step: 5 })
          .layoutWeight(1)
          .onChange((v: number) => {
            this.opacityPct = v;
            // 百分比换算为 [0.1, 1] 的不透明度
            this.engine.styleOpacity = v / 100;
          })
        Text(this.opacityPct.toFixed(0) + '%').fontSize(11).fontColor('#FFFFFF').width(36)
      }
      .width('100%')
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
    .backgroundColor('#1B1B1B')
  }

  /**
   * 橡皮参数面板构建器。
   *
   * 提供橡皮大小滑杆（6-80），实时同步引擎 eraserRadius。
   */
  @Builder
  EraserPanel() {
    Row({ space: 6 }) {
      Text('大小').fontSize(11).fontColor('#AAAAAA').width(36)
      Slider({ value: this.eraserSize, min: 6, max: 80 })
        .layoutWeight(1)
        .onChange((v: number) => {
          this.eraserSize = v;
          this.engine.eraserRadius = v;
        })
      Text(this.eraserSize.toFixed(0)).fontSize(11).fontColor('#FFFFFF').width(28)
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
    .backgroundColor('#1B1B1B')
  }

  /**
   * 文字参数面板构建器。
   *
   * 包含色板行与字号滑杆（12-96），实时同步引擎 textSize。
   */
  @Builder
  TextPanel() {
    Column({ space: 8 }) {
      this.ColorSwatches()
      Row({ space: 6 }) {
        Text('字号').fontSize(11).fontColor('#AAAAAA').width(36)
        Slider({ value: this.textSize, min: 12, max: 96 })
          .layoutWeight(1)
          .onChange((v: number) => {
            this.textSize = v;
            this.engine.textSize = v;
          })
        Text(this.textSize.toFixed(0)).fontSize(11).fontColor('#FFFFFF').width(28)
      }
      .width('100%')
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
    .backgroundColor('#1B1B1B')
  }

  /**
   * 裁剪确认面板构建器。
   *
   * 提供提示文案与「取消」「确认裁剪」按钮，
   * 分别调用 cancelCrop / confirmCrop。
   */
  @Builder
  CropPanel() {
    Row({ space: 10 }) {
      Text('拖动边角调整裁剪区域').fontSize(11).fontColor('#AAAAAA').layoutWeight(1)
      Button('取消')
        .fontSize(13)
        .height(30)
        .backgroundColor('#3A3A3A')
        .fontColor('#FFFFFF')
        .onClick(() => {
          this.cancelCrop();
        })
      Button('确认裁剪')
        .fontSize(13)
        .height(30)
        .backgroundColor('#0F82FF')
        .fontColor('#FFFFFF')
        .onClick(() => {
          this.confirmCrop();
        })
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
    .backgroundColor('#1B1B1B')
  }

  /**
   * 亮度 / 对比度调节面板构建器。
   *
   * 两个滑杆范围均为 -100 ~ 100，拖动结束（End）或点击（Click）时
   * 才提交调节（commitAdjust），避免拖动过程中反复做像素处理；
   * 「重置调节」按钮将两项归零。
   */
  @Builder
  AdjustPanel() {
    Column({ space: 6 }) {
      Row({ space: 6 }) {
        Text('亮度').fontSize(11).fontColor('#AAAAAA').width(44)
        Slider({ value: this.adjustBrightness, min: -100, max: 100, step: 1 })
          .layoutWeight(1)
          .onChange((v: number, mode: SliderChangeMode) => {
            this.adjustBrightness = v;
            // 松手 / 点击时才提交，避免拖动中频繁像素处理
            if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
              this.commitAdjust();
            }
          })
        Text(this.adjustBrightness.toFixed(0)).fontSize(11).fontColor('#FFFFFF').width(32)
      }
      .width('100%')
      Row({ space: 6 }) {
        Text('对比度').fontSize(11).fontColor('#AAAAAA').width(44)
        Slider({ value: this.adjustContrast, min: -100, max: 100, step: 1 })
          .layoutWeight(1)
          .onChange((v: number, mode: SliderChangeMode) => {
            this.adjustContrast = v;
            if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
              this.commitAdjust();
            }
          })
        Text(this.adjustContrast.toFixed(0)).fontSize(11).fontColor('#FFFFFF').width(32)
      }
      .width('100%')
      Row() {
        Button('重置调节')
          .fontSize(12)
          .height(28)
          .backgroundColor('#3A3A3A')
          .fontColor('#FFFFFF')
          .enabled(!this.busy)
          .onClick(() => {
            this.resetAdjust();
          })
      }
      .width('100%')
      .justifyContent(FlexAlign.End)
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
    .backgroundColor('#1B1B1B')
  }

  /**
   * 参数面板宿主构建器：按当前工具分发到对应面板。
   *
   * 裁剪 → CropPanel，调节 → AdjustPanel，橡皮 → EraserPanel，
   * 文字 → TextPanel，画笔 / 图形类 → DrawPanel，浏览模式不显示面板。
   */
  @Builder
  PanelHost() {
    if (this.uiTool === ToolKind.CROP) {
      this.CropPanel()
    } else if (this.uiTool === ToolKind.ADJUST) {
      this.AdjustPanel()
    } else if (this.uiTool === ToolKind.ERASER) {
      this.EraserPanel()
    } else if (this.uiTool === ToolKind.TEXT) {
      this.TextPanel()
    } else if (this.uiTool === ToolKind.BRUSH || this.uiTool === ToolKind.LINE || this.uiTool === ToolKind.RECT ||
      this.uiTool === ToolKind.CIRCLE || this.uiTool === ToolKind.ELLIPSE || this.uiTool === ToolKind.DOT) {
      this.DrawPanel()
    }
  }

  /**
   * 判断操作按钮是否可用。
   *
   * 撤销按钮需存在可撤销历史；其余操作需已加载图片；
   * 所有操作在异步忙态下均不可用。
   *
   * @param kind 操作命令
   * @returns 按钮是否可用
   */
  private opEnabled(kind: OpCmd): boolean {
    if (kind === OpCmd.UNDO) {
      return this.canUndo && !this.busy;
    }
    return this.hasImage && !this.busy;
  }

  /**
   * 执行操作条命令：按命令分发到对应处理方法。
   *
   * @param kind 操作命令
   */
  private runOp(kind: OpCmd): void {
    if (kind === OpCmd.UNDO) {
      this.doUndo();
    } else if (kind === OpCmd.REDO) {
      this.doRedo();
    } else if (kind === OpCmd.ROTATE) {
      this.doRotate();
    } else if (kind === OpCmd.FLIP_H) {
      this.doFlipH();
    } else if (kind === OpCmd.FLIP_V) {
      this.doFlipV();
    } else if (kind === OpCmd.WATERMARK) {
      this.doWatermark();
    } else {
      this.doFit();
    }
  }

  /**
   * 操作条通用按钮构建器。
   *
   * 依据 opEnabled 呈现可用 / 禁用两种配色，点击时执行 runOp。
   *
   * @param label 按钮文案
   * @param kind  操作命令
   */
  @Builder
  OpButton(label: string, kind: OpCmd) {
    Button(label)
      .fontSize(12)
      .height(28)
      .padding({ left: 10, right: 10 })
      .backgroundColor(this.opEnabled(kind) ? '#3A3A3A' : '#262626')
      .fontColor(this.opEnabled(kind) ? '#FFFFFF' : '#666666')
      .enabled(this.opEnabled(kind))
      .onClick(() => {
        this.runOp(kind);
      })
  }

  /**
   * 工具条通用按钮构建器。
   *
   * 当前选中工具呈高亮态（蓝底白字），点击时调用 selectTool；
   * 未加载图片或忙态时禁用。
   *
   * @param label 按钮文案
   * @param tool  目标工具
   */
  @Builder
  ToolButton(label: string, tool: ToolKind) {
    Text(label)
      .fontSize(12)
      .fontColor(this.uiTool === tool ? '#FFFFFF' : '#BBBBBB')
      .textAlign(TextAlign.Center)
      .height(32)
      .padding({ left: 12, right: 12 })
      .borderRadius(16)
      .backgroundColor(this.uiTool === tool ? '#0F82FF' : '#2A2A2A')
      .enabled(this.hasImage && !this.busy)
      .onClick(() => {
        this.selectTool(tool);
      })
  }

  /** 页面主构建：顶栏 → 画布 → 状态栏 → 参数面板 → 操作条 → 工具条。 */
  build() {
    Column() {
      // ---------------- 顶栏：标题 + 打开 + 保存 ----------------
      Row({ space: 8 }) {
        Text('鸿绘')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor('#FFFFFF')
        Blank()
        Button(this.collabActive ? '退出协同' : '协同')
          .fontSize(13)
          .height(30)
          .padding({ left: 10, right: 10 })
          .backgroundColor(this.collabActive ? '#663333' : '#3A3A3A')
          .fontColor('#FFFFFF')
          .onClick(() => {
            if (this.collabActive) {
              this.leaveCollab();
            } else {
              this.collabDialog.open();
            }
          })
        Button('分享')
          .fontSize(13)
          .height(30)
          .padding({ left: 10, right: 10 })
          .backgroundColor('#3A3A3A')
          .fontColor('#FFFFFF')
          .enabled(this.hasImage && !this.busy)
          .onClick(() => {
            this.doShare();
          })
        Button('打开')
          .fontSize(13)
          .height(30)
          .padding({ left: 10, right: 10 })
          .backgroundColor('#3A3A3A')
          .fontColor('#FFFFFF')
          .enabled(!this.busy)
          .onClick(() => {
            this.doOpen();
          })
        // 安全组件 SaveButton：授权临时写图库权限，点击后保存
        SaveButton({ icon: SaveIconStyle.FULL_FILLED, text: SaveDescription.SAVE_IMAGE, buttonType: ButtonType.Capsule })
          .enabled(this.hasImage && !this.busy)
          .onClick(() => {
            this.doSave();
          })
      }
      .width('100%')
      .height(52)
      .padding({ left: 12, right: 12 })
      .backgroundColor('#111111')

      // ---------------- 协作者条：房间 IP + 成员列表（协同中显示） ----------------
      if (this.collabActive) {
        Row({ space: 8 }) {
          Text(this.collabIsHost
            ? '房间 ' + (this.collabIp.length > 0 ? this.collabIp : 'IP未知') + ':' + DEFAULT_COLLAB_PORT.toString()
            : '协同中 · 房主 ' + this.collabIp)
            .fontSize(11)
            .fontColor('#AAAAAA')
            .maxLines(1)
          Scroll() {
            Row({ space: 6 }) {
              ForEach(this.collabMembers, (m: RoomMember) => {
                Row({ space: 4 }) {
                  Text('')
                    .width(10)
                    .height(10)
                    .borderRadius(5)
                    .backgroundColor(memberColor(m.colorIndex))
                  Text(m.userName + (m.isHost ? '（房主）' : ''))
                    .fontSize(11)
                    .fontColor('#DDDDDD')
                    .maxLines(1)
                }
                .padding({ left: 6, right: 6, top: 3, bottom: 3 })
                .borderRadius(11)
                .backgroundColor('#262626')
              }, (m: RoomMember) => m.userId)
            }
          }
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .layoutWeight(1)
        }
        .width('100%')
        .height(32)
        .padding({ left: 12, right: 12 })
        .backgroundColor('#111111')
      }

      // ---------------- 画布区：引擎渲染 + 触摸交互 ----------------
      Canvas(this.ctx)
        .width('100%')
        .layoutWeight(1)
        .onReady(() => {
          this.syncViewport();
        })
        .onTouch((event: TouchEvent) => {
          if (this.busy) {
            return;
          }
          this.engine.onTouch(event);
          this.zoomPct = this.engine.getZoomPercent();
          // 触摸结束后操作账目已变化（如画完一笔），同步撤销 / 重做按钮可用态
          this.canUndo = this.engine.canUndo();
          this.canRedo = this.engine.canRedo();
        })
        .onAreaChange((_oldArea: Area, _newArea: Area) => {
          this.syncViewport();
        })

      // ---------------- 状态栏：缩放比 + 提示 + 忙态指示 ----------------
      Row({ space: 8 }) {
        Text(this.zoomPct)
          .fontSize(11)
          .fontColor('#AAAAAA')
          .width(44)
        Text(this.hintMsg)
          .fontSize(11)
          .fontColor('#AAAAAA')
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.busy) {
          LoadingProgress()
            .width(16)
            .height(16)
            .color('#FFFFFF')
        }
      }
      .width('100%')
      .height(26)
      .padding({ left: 12, right: 12 })
      .backgroundColor('#111111')

      // ---------------- 参数面板（随工具切换） ----------------
      this.PanelHost()

      // ---------------- 操作条：撤销 / 重做 / 旋转 / 翻转 / 水印 / 适应 ----------------
      Scroll() {
        Row({ space: 8 }) {
          this.OpButton('撤销', OpCmd.UNDO)
          this.OpButton('重做', OpCmd.REDO)
          this.OpButton('旋转90°', OpCmd.ROTATE)
          this.OpButton('水平翻转', OpCmd.FLIP_H)
          this.OpButton('垂直翻转', OpCmd.FLIP_V)
          this.OpButton('水印', OpCmd.WATERMARK)
          this.OpButton('适应屏幕', OpCmd.FIT)
        }
        .padding({ left: 12, right: 12 })
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')
      .height(42)
      .backgroundColor('#111111')

      // ---------------- 工具条：全部编辑工具入口 ----------------
      Scroll() {
        Row({ space: 8 }) {
          this.ToolButton('选择', ToolKind.NONE)
          this.ToolButton('画笔', ToolKind.BRUSH)
          this.ToolButton('橡皮', ToolKind.ERASER)
          this.ToolButton('直线', ToolKind.LINE)
          this.ToolButton('矩形', ToolKind.RECT)
          this.ToolButton('圆形', ToolKind.CIRCLE)
          this.ToolButton('椭圆', ToolKind.ELLIPSE)
          this.ToolButton('圆点', ToolKind.DOT)
          this.ToolButton('文字', ToolKind.TEXT)
          this.ToolButton('裁剪', ToolKind.CROP)
          this.ToolButton('调节', ToolKind.ADJUST)
        }
        .padding({ left: 12, right: 12 })
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')
      .height(52)
      .backgroundColor('#111111')
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#111111')
  }
}
