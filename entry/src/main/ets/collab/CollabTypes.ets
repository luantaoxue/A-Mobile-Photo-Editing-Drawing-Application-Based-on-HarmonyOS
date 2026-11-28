/**
 * @file CollabTypes.ets
 * @brief 协同编辑协议层：操作、瞬态在线状态、房间成员的数据契约与序列化工具
 *
 * 协同采用「操作同步（Op-based）」模型：各端把编辑动作封装为 EditOp 广播，
 * 接收端重放得到一致状态。所有载荷（payload）均为 JSON 字符串，字段全部为
 * 基础类型，保证跨端序列化安全。
 *
 * 操作定序约定：
 * - 房主（TcpHost）为定序者：成员提交的操作经房主按到达顺序广播；
 * - 新增覆盖物 / 擦除为可交换操作，成员端可"乐观生效"（先应用再广播）；
 * - 全局字段（旋转 / 翻转 / 调节 / 裁剪 / 重置）与协同撤销不乐观生效，
 *   统一以房主广播顺序应用（最后写入优先 LWW），保证各端一致。
 *
 * @author 鸿绘开发团队
 * @date 2026-11-28
 */

import { OverlayKind, OverlayObject, Pt } from '../model/EditorTypes';

/** 协同房间默认 TCP 端口。 */
export const DEFAULT_COLLAB_PORT: number = 8899;

/** 协作者头像 / 光标配色（按入会顺序分配）。 */
export const MEMBER_COLORS: string[] = [
  '#FF4D4F', '#1677FF', '#52C41A', '#722ED1',
  '#FA8C16', '#13C2C2', '#EB2F96', '#FADB14'
];

/**
 * 按颜色序号取协作者颜色（越界时取模循环）。
 *
 * @param colorIndex 房主分配的颜色序号
 * @returns #RRGGBB 颜色字符串
 */
export function memberColor(colorIndex: number): string {
  const n: number = MEMBER_COLORS.length;
  const i: number = ((colorIndex % n) + n) % n;
  return MEMBER_COLORS[i];
}

/**
 * 协同操作类型枚举。
 *
 * ADD_OVERLAY / ERASE_OVERLAYS 为可交换操作（成员乐观生效）；
 * SET_GLOBAL / UNDO_MINE 为需定序操作（仅房主立即生效，成员待广播回包）。
 */
export enum OpKind {
  /** 新增覆盖物（笔迹 / 图形 / 圆点 / 文字 / 水印）。 */
  ADD_OVERLAY = 0,
  /** 擦除覆盖物（按 id 列表整条移除）。 */
  ERASE_OVERLAYS = 1,
  /** 全局字段变更（旋转 / 翻转 / 亮度对比度 / 裁剪 / 重置）。 */
  SET_GLOBAL = 2,
  /** 撤销本机之前提交的某个操作。 */
  UNDO_MINE = 3
}

/**
 * 协同操作。
 *
 * 一次编辑动作的最小广播单元，经房主定序后各端按序重放。
 */
export class EditOp {
  /** 操作唯一标识（uuid，接收端去重 / 撤销引用）。 */
  opId: string = '';
  /** 提交者用户标识。 */
  userId: string = '';
  /** 提交者昵称（供日志与提示）。 */
  userName: string = '';
  /** 操作类型。 */
  kind: OpKind = OpKind.ADD_OVERLAY;
  /** 操作载荷（JSON 字符串，结构由 kind 决定）。 */
  payload: string = '';
  /** 提交时间戳（ms，调试用）。 */
  ts: number = 0;
}

/** ADD_OVERLAY 载荷：新增覆盖物。 */
export class AddOpPayload {
  /** 覆盖物序列化 JSON（OverlayData 结构）。 */
  overlay: string = '';
}

/** ERASE_OVERLAYS 载荷：擦除覆盖物。 */
export class EraseOpPayload {
  /** 被删除的覆盖物 id 列表（逗号分隔）。 */
  ids: string = '';
  /** 被删除的覆盖物序列化 JSON 列表（供协同撤销恢复）。 */
  overlays: string[] = [];
}

/**
 * SET_GLOBAL 载荷：全局字段变更。
 *
 * 新值字段按 has* 标志生效；prev* 字段为变更前快照，
 * 供协同撤销（UNDO_MINE）恢复使用。
 */
export class GlobalOpPayload {
  // ---------------- 新值 ----------------
  /** 是否携带变换（旋转 / 翻转）。 */
  hasTransform: boolean = false;
  /** 旋转角（度）。 */
  rotation: number = 0;
  /** 是否水平翻转。 */
  flipH: boolean = false;
  /** 是否垂直翻转。 */
  flipV: boolean = false;
  /** 是否携带亮度 / 对比度调节。 */
  hasAdjust: boolean = false;
  /** 亮度 [-100, 100]。 */
  brightness: number = 0;
  /** 对比度 [-100, 100]。 */
  contrast: number = 0;
  /** 是否携带裁剪（imgRect 变更）。 */
  hasCrop: boolean = false;
  /** 裁剪后图片区域 x。 */
  imgX: number = 0;
  /** 裁剪后图片区域 y。 */
  imgY: number = 0;
  /** 裁剪后图片区域宽。 */
  imgW: number = 0;
  /** 裁剪后图片区域高。 */
  imgH: number = 0;
  /** 是否重置（清空全部编辑回到初始状态；不参与撤销）。 */
  isReset: boolean = false;
  // ---------------- 变更前快照（供撤销） ----------------
  /** 快照是否有效。 */
  prevValid: boolean = false;
  /** 变更前旋转角。 */
  prevRotation: number = 0;
  /** 变更前水平翻转。 */
  prevFlipH: boolean = false;
  /** 变更前垂直翻转。 */
  prevFlipV: boolean = false;
  /** 变更前亮度。 */
  prevBrightness: number = 0;
  /** 变更前对比度。 */
  prevContrast: number = 0;
  /** 变更前图片区域 x。 */
  prevImgX: number = 0;
  /** 变更前图片区域 y。 */
  prevImgY: number = 0;
  /** 变更前图片区域宽。 */
  prevImgW: number = 0;
  /** 变更前图片区域高。 */
  prevImgH: number = 0;
}

/** UNDO_MINE 载荷：撤销指定操作。 */
export class UndoOpPayload {
  /** 被撤销操作的完整 JSON（EditOp 结构）。 */
  inner: string = '';
}

/**
 * 瞬态在线状态（不入操作历史，80ms 节流广播）。
 *
 * 用于渲染远端协作者的光标、正在绘制的草稿与"正在输入"提示。
 */
export class PresencePayload {
  /** 光标图像坐标 x；-1 表示未在触摸。 */
  cursorX: number = -1;
  /** 光标图像坐标 y。 */
  cursorY: number = -1;
  /** 当前工具（ToolKind 数值）。 */
  tool: number = -1;
  /** 正在绘制的覆盖物 JSON；'' 表示无。 */
  draft: string = '';
  /** 是否正在输入文字。 */
  typing: boolean = false;
  /** 待输入文字位置 x（图像坐标）。 */
  typingX: number = -1;
  /** 待输入文字位置 y（图像坐标）。 */
  typingY: number = -1;
}

/** 房间成员。 */
export class RoomMember {
  /** 用户标识。 */
  userId: string = '';
  /** 昵称。 */
  userName: string = '';
  /** 颜色序号（入会顺序分配）。 */
  colorIndex: number = 0;
  /** 是否房主。 */
  isHost: boolean = false;
}

/**
 * 远端成员在线状态（接收端渲染用）。
 *
 * 由会话层从 PRESENCE 消息构建，交由引擎在画布上渲染。
 */
export class RemotePresence {
  /** 用户标识。 */
  userId: string = '';
  /** 昵称。 */
  userName: string = '';
  /** 颜色序号。 */
  colorIndex: number = 0;
  /** 渲染颜色（#RRGGBB）。 */
  color: string = '#FFFFFF';
  /** 瞬态状态。 */
  presence: PresencePayload = new PresencePayload();
  /** 最近一次更新时间戳（ms），超过 3 秒未更新视为离屏隐藏。 */
  lastTs: number = 0;
  /** 草稿解析缓存（收到 PRESENCE 时解析一次，绘制时直接复用）。 */
  draftOv: OverlayObject | undefined = undefined;
}

/** TCP 消息类型。 */
export enum CollabMsgType {
  /** 成员 → 房主：入会申请。 */
  HELLO = 'hello',
  /** 房主 → 成员：入会结果（颜色 / 成员表 / 全量操作历史）。 */
  WELCOME = 'welcome',
  /** 房主 → 全体：成员列表变更。 */
  ROSTER = 'roster',
  /** 双向：操作提交（成员 → 房主）与定序广播（房主 → 全体）。 */
  OP = 'op',
  /** 双向：瞬态在线状态（房主即时转发，不入历史）。 */
  PRESENCE = 'presence',
  /** 房主 → 成员：底图同步分块（成员入会时同步房主图片）。 */
  IMG = 'img',
  /** 成员 → 房主：底图完整性校验失败，请求重发。 */
  RESYNC = 'resync',
  /** 离开通知。 */
  BYE = 'bye'
}

/**
 * TCP 消息信封。
 *
 * 长度前缀分帧后传输的 JSON 结构，字段全部为基础类型。
 */
export class CollabMessage {
  /** 消息类型（CollabMsgType 值）。 */
  t: string = '';
  /** 发送者用户标识。 */
  userId: string = '';
  /** 发送者昵称。 */
  userName: string = '';
  /** 发送者颜色序号。 */
  colorIndex: number = -1;
  /** 成员表 JSON（RoomMember 数组）。 */
  members: string = '';
  /** 全量操作历史 JSON（EditOp 数组，仅 WELCOME）。 */
  history: string = '';
  /** 操作 JSON（EditOp，仅 OP）。 */
  op: string = '';
  /** 瞬态状态 JSON（PresencePayload，仅 PRESENCE）。 */
  presence: string = '';
  /** 底图分块序号（从 0 起，仅 IMG）。 */
  imgIndex: number = -1;
  /** 底图分块总数（仅 IMG）。 */
  imgTotal: number = 0;
  /** 底图分块数据（Base64 文本，仅 IMG）。 */
  imgData: string = '';
  /** 底图 Base64 总字符数（完整性校验用，仅 IMG）。 */
  imgLen: number = 0;
  /** 底图 Base64 字符码求和（完整性校验用，仅 IMG）。 */
  imgSum: number = 0;
}

/**
 * 覆盖物序列化模型（JSON 契约）。
 *
 * 笔迹点扁平化为 px 数组 [x0, y0, x1, y1, ...]，字段全部为基础类型。
 */
export class OverlayData {
  /** 覆盖物类型（OverlayKind 数值）。 */
  kind: number = 0;
  /** 颜色（#RRGGBB）。 */
  color: string = '';
  /** 描边宽度。 */
  strokeWidth: number = 0;
  /** 不透明度 [0, 1]。 */
  opacity: number = 1;
  /** 文字内容。 */
  text: string = '';
  /** 字号。 */
  fontSize: number = 0;
  /** 起点 x。 */
  x1: number = 0;
  /** 起点 y。 */
  y1: number = 0;
  /** 终点 x。 */
  x2: number = 0;
  /** 终点 y。 */
  y2: number = 0;
  /** 覆盖物 id（协同引用 / 撤销依据）。 */
  id: string = '';
  /** 作者用户标识。 */
  author: string = '';
  /** 笔迹点扁平数组。 */
  px: number[] = [];
}

/**
 * 序列化覆盖物为 JSON。
 *
 * @param ov 覆盖物
 * @returns OverlayData 结构的 JSON 字符串
 */
export function overlayToJson(ov: OverlayObject): string {
  const d: OverlayData = new OverlayData();
  d.kind = ov.kind;
  d.color = ov.color;
  d.strokeWidth = ov.strokeWidth;
  d.opacity = ov.opacity;
  d.text = ov.text;
  d.fontSize = ov.fontSize;
  d.x1 = ov.x1;
  d.y1 = ov.y1;
  d.x2 = ov.x2;
  d.y2 = ov.y2;
  d.id = ov.id;
  d.author = ov.author;
  const px: number[] = [];
  for (let i: number = 0; i < ov.pts.length; i++) {
    px.push(ov.pts[i].x);
    px.push(ov.pts[i].y);
  }
  d.px = px;
  return JSON.stringify(d);
}

/**
 * 将数值映射为 OverlayKind 枚举（未知值退化为 STROKE）。
 *
 * @param k 数值
 * @returns 对应枚举
 */
function numToOverlayKind(k: number): OverlayKind {
  if (k === OverlayKind.LINE) {
    return OverlayKind.LINE;
  }
  if (k === OverlayKind.RECT) {
    return OverlayKind.RECT;
  }
  if (k === OverlayKind.CIRCLE) {
    return OverlayKind.CIRCLE;
  }
  if (k === OverlayKind.ELLIPSE) {
    return OverlayKind.ELLIPSE;
  }
  if (k === OverlayKind.DOT) {
    return OverlayKind.DOT;
  }
  if (k === OverlayKind.TEXT) {
    return OverlayKind.TEXT;
  }
  if (k === OverlayKind.WATERMARK) {
    return OverlayKind.WATERMARK;
  }
  return OverlayKind.STROKE;
}

/**
 * 反序列化覆盖物。
 *
 * @param json OverlayData 结构 JSON
 * @returns 覆盖物；解析失败或字段非法时返回 undefined
 */
export function overlayFromJson(json: string): OverlayObject | undefined {
  if (json.length === 0) {
    return undefined;
  }
  try {
    const raw: OverlayData = JSON.parse(json) as OverlayData;
    if (typeof raw.kind !== 'number' || typeof raw.color !== 'string' || raw.color.length === 0) {
      return undefined;
    }
    const ov: OverlayObject = new OverlayObject(numToOverlayKind(raw.kind), raw.color,
      typeof raw.strokeWidth === 'number' && raw.strokeWidth > 0 ? raw.strokeWidth : 6,
      typeof raw.opacity === 'number' && raw.opacity > 0 ? raw.opacity : 1);
    ov.text = typeof raw.text === 'string' ? raw.text : '';
    ov.fontSize = typeof raw.fontSize === 'number' ? raw.fontSize : 36;
    ov.x1 = typeof raw.x1 === 'number' ? raw.x1 : 0;
    ov.y1 = typeof raw.y1 === 'number' ? raw.y1 : 0;
    ov.x2 = typeof raw.x2 === 'number' ? raw.x2 : 0;
    ov.y2 = typeof raw.y2 === 'number' ? raw.y2 : 0;
    ov.id = typeof raw.id === 'string' ? raw.id : '';
    ov.author = typeof raw.author === 'string' ? raw.author : '';
    if (raw.px instanceof Array) {
      const pts: Pt[] = [];
      for (let i: number = 0; i + 1 < raw.px.length; i += 2) {
        const x: number = raw.px[i];
        const y: number = raw.px[i + 1];
        if (typeof x === 'number' && typeof y === 'number') {
          pts.push(new Pt(x, y));
        }
      }
      ov.pts = pts;
    }
    return ov;
  } catch (err) {
    return undefined;
  }
}

/**
 * 将数值映射为 OpKind 枚举（未知值返回 ADD_OVERLAY）。
 *
 * @param k 数值
 * @returns 对应枚举
 */
function numToOpKind(k: number): OpKind {
  if (k === OpKind.ERASE_OVERLAYS) {
    return OpKind.ERASE_OVERLAYS;
  }
  if (k === OpKind.SET_GLOBAL) {
    return OpKind.SET_GLOBAL;
  }
  if (k === OpKind.UNDO_MINE) {
    return OpKind.UNDO_MINE;
  }
  return OpKind.ADD_OVERLAY;
}

/**
 * 序列化操作为 JSON。
 *
 * @param op 操作
 * @returns EditOp 结构 JSON
 */
export function opToJson(op: EditOp): string {
  return JSON.stringify(op);
}

/**
 * 反序列化操作。
 *
 * @param json EditOp 结构 JSON
 * @returns 操作；解析失败返回 undefined
 */
export function opFromJson(json: string): EditOp | undefined {
  try {
    const raw: EditOp = JSON.parse(json) as EditOp;
    if (typeof raw.opId !== 'string' || raw.opId.length === 0 ||
      typeof raw.userId !== 'string' || typeof raw.kind !== 'number') {
      return undefined;
    }
    const op: EditOp = new EditOp();
    op.opId = raw.opId;
    op.userId = raw.userId;
    op.userName = typeof raw.userName === 'string' ? raw.userName : '';
    op.kind = numToOpKind(raw.kind);
    op.payload = typeof raw.payload === 'string' ? raw.payload : '';
    op.ts = typeof raw.ts === 'number' ? raw.ts : 0;
    return op;
  } catch (err) {
    return undefined;
  }
}

/**
 * 序列化操作数组为 JSON（WELCOME 历史回放用）。
 *
 * @param ops 操作数组
 * @returns JSON 字符串
 */
export function opsToJsonArray(ops: EditOp[]): string {
  return JSON.stringify(ops);
}

/**
 * 反序列化操作数组。
 *
 * @param json EditOp 数组 JSON
 * @returns 操作数组（跳过解析失败的元素）
 */
export function opsFromJsonArray(json: string): EditOp[] {
  const out: EditOp[] = [];
  if (json.length === 0) {
    return out;
  }
  try {
    const arr: Object | null = JSON.parse(json);
    if (arr instanceof Array) {
      for (let i: number = 0; i < arr.length; i++) {
        const item: EditOp | undefined = opFromJson(JSON.stringify(arr[i]));
        if (item !== undefined) {
          out.push(item);
        }
      }
    }
  } catch (err) {
  }
  return out;
}

/**
 * 拆分逗号分隔的 id 列表。
 *
 * @param joined 逗号分隔字符串
 * @returns 非空 id 数组
 */
export function splitIds(joined: string): string[] {
  const out: string[] = [];
  if (joined.length === 0) {
    return out;
  }
  const parts: string[] = joined.split(',');
  for (let i: number = 0; i < parts.length; i++) {
    if (parts[i].length > 0) {
      out.push(parts[i]);
    }
  }
  return out;
}

/**
 * 反序列化 ADD_OVERLAY 载荷。
 *
 * @param json 载荷 JSON
 * @returns 载荷；解析失败返回 undefined
 */
export function addPlFromJson(json: string): AddOpPayload | undefined {
  try {
    const raw: AddOpPayload = JSON.parse(json) as AddOpPayload;
    if (typeof raw.overlay !== 'string') {
      return undefined;
    }
    const pl: AddOpPayload = new AddOpPayload();
    pl.overlay = raw.overlay;
    return pl;
  } catch (err) {
    return undefined;
  }
}

/**
 * 反序列化 ERASE_OVERLAYS 载荷。
 *
 * @param json 载荷 JSON
 * @returns 载荷；解析失败返回 undefined
 */
export function erasePlFromJson(json: string): EraseOpPayload | undefined {
  try {
    const raw: EraseOpPayload = JSON.parse(json) as EraseOpPayload;
    if (typeof raw.ids !== 'string' || !(raw.overlays instanceof Array)) {
      return undefined;
    }
    const pl: EraseOpPayload = new EraseOpPayload();
    pl.ids = raw.ids;
    const list: string[] = [];
    for (let i: number = 0; i < raw.overlays.length; i++) {
      if (typeof raw.overlays[i] === 'string') {
        list.push(raw.overlays[i]);
      }
    }
    pl.overlays = list;
    return pl;
  } catch (err) {
    return undefined;
  }
}

/**
 * 反序列化 SET_GLOBAL 载荷。
 *
 * @param json 载荷 JSON
 * @returns 载荷；解析失败返回 undefined
 */
export function globalPlFromJson(json: string): GlobalOpPayload | undefined {
  try {
    const raw: GlobalOpPayload = JSON.parse(json) as GlobalOpPayload;
    if (typeof raw.hasTransform !== 'boolean' && typeof raw.isReset !== 'boolean') {
      return undefined;
    }
    const pl: GlobalOpPayload = new GlobalOpPayload();
    pl.hasTransform = raw.hasTransform === true;
    pl.rotation = typeof raw.rotation === 'number' ? raw.rotation : 0;
    pl.flipH = raw.flipH === true;
    pl.flipV = raw.flipV === true;
    pl.hasAdjust = raw.hasAdjust === true;
    pl.brightness = typeof raw.brightness === 'number' ? raw.brightness : 0;
    pl.contrast = typeof raw.contrast === 'number' ? raw.contrast : 0;
    pl.hasCrop = raw.hasCrop === true;
    pl.imgX = typeof raw.imgX === 'number' ? raw.imgX : 0;
    pl.imgY = typeof raw.imgY === 'number' ? raw.imgY : 0;
    pl.imgW = typeof raw.imgW === 'number' ? raw.imgW : 0;
    pl.imgH = typeof raw.imgH === 'number' ? raw.imgH : 0;
    pl.isReset = raw.isReset === true;
    pl.prevValid = raw.prevValid === true;
    pl.prevRotation = typeof raw.prevRotation === 'number' ? raw.prevRotation : 0;
    pl.prevFlipH = raw.prevFlipH === true;
    pl.prevFlipV = raw.prevFlipV === true;
    pl.prevBrightness = typeof raw.prevBrightness === 'number' ? raw.prevBrightness : 0;
    pl.prevContrast = typeof raw.prevContrast === 'number' ? raw.prevContrast : 0;
    pl.prevImgX = typeof raw.prevImgX === 'number' ? raw.prevImgX : 0;
    pl.prevImgY = typeof raw.prevImgY === 'number' ? raw.prevImgY : 0;
    pl.prevImgW = typeof raw.prevImgW === 'number' ? raw.prevImgW : 0;
    pl.prevImgH = typeof raw.prevImgH === 'number' ? raw.prevImgH : 0;
    return pl;
  } catch (err) {
    return undefined;
  }
}

/**
 * 反序列化 UNDO_MINE 载荷。
 *
 * @param json 载荷 JSON
 * @returns 载荷；解析失败返回 undefined
 */
export function undoPlFromJson(json: string): UndoOpPayload | undefined {
  try {
    const raw: UndoOpPayload = JSON.parse(json) as UndoOpPayload;
    if (typeof raw.inner !== 'string') {
      return undefined;
    }
    const pl: UndoOpPayload = new UndoOpPayload();
    pl.inner = raw.inner;
    return pl;
  } catch (err) {
    return undefined;
  }
}

/**
 * 序列化瞬态状态。
 *
 * @param p 瞬态状态
 * @returns JSON 字符串
 */
export function presenceToJson(p: PresencePayload): string {
  return JSON.stringify(p);
}

/**
 * 反序列化瞬态状态（字段缺失时取默认值）。
 *
 * @param json PresencePayload JSON
 * @returns 瞬态状态
 */
export function presenceFromJson(json: string): PresencePayload {
  const p: PresencePayload = new PresencePayload();
  try {
    const raw: PresencePayload = JSON.parse(json) as PresencePayload;
    p.cursorX = typeof raw.cursorX === 'number' ? raw.cursorX : -1;
    p.cursorY = typeof raw.cursorY === 'number' ? raw.cursorY : -1;
    p.tool = typeof raw.tool === 'number' ? raw.tool : -1;
    p.draft = typeof raw.draft === 'string' ? raw.draft : '';
    p.typing = raw.typing === true;
    p.typingX = typeof raw.typingX === 'number' ? raw.typingX : -1;
    p.typingY = typeof raw.typingY === 'number' ? raw.typingY : -1;
  } catch (err) {
  }
  return p;
}

/**
 * 序列化成员表。
 *
 * @param members 成员数组
 * @returns JSON 字符串
 */
export function membersToJson(members: RoomMember[]): string {
  return JSON.stringify(members);
}

/**
 * 反序列化成员表。
 *
 * @param json RoomMember 数组 JSON
 * @returns 成员数组（跳过解析失败的元素）
 */
export function membersFromJson(json: string): RoomMember[] {
  const out: RoomMember[] = [];
  if (json.length === 0) {
    return out;
  }
  try {
    const arr: Object | null = JSON.parse(json);
    if (arr instanceof Array) {
      for (let i: number = 0; i < arr.length; i++) {
        const raw: RoomMember = JSON.parse(JSON.stringify(arr[i])) as RoomMember;
        if (typeof raw.userId !== 'string' || raw.userId.length === 0) {
          continue;
        }
        const m: RoomMember = new RoomMember();
        m.userId = raw.userId;
        m.userName = typeof raw.userName === 'string' ? raw.userName : '';
        m.colorIndex = typeof raw.colorIndex === 'number' ? raw.colorIndex : 0;
        m.isHost = raw.isHost === true;
        out.push(m);
      }
    }
  } catch (err) {
  }
  return out;
}

/**
 * 反序列化 TCP 消息信封。
 *
 * @param json CollabMessage JSON
 * @returns 消息；类型缺失时返回 undefined
 */
export function msgFromJson(json: string): CollabMessage | undefined {
  try {
    const raw: CollabMessage = JSON.parse(json) as CollabMessage;
    if (typeof raw.t !== 'string' || raw.t.length === 0) {
      return undefined;
    }
    const m: CollabMessage = new CollabMessage();
    m.t = raw.t;
    m.userId = typeof raw.userId === 'string' ? raw.userId : '';
    m.userName = typeof raw.userName === 'string' ? raw.userName : '';
    m.colorIndex = typeof raw.colorIndex === 'number' ? raw.colorIndex : -1;
    m.members = typeof raw.members === 'string' ? raw.members : '';
    m.history = typeof raw.history === 'string' ? raw.history : '';
    m.op = typeof raw.op === 'string' ? raw.op : '';
    m.presence = typeof raw.presence === 'string' ? raw.presence : '';
    m.imgIndex = typeof raw.imgIndex === 'number' ? raw.imgIndex : -1;
    m.imgTotal = typeof raw.imgTotal === 'number' ? raw.imgTotal : 0;
    m.imgData = typeof raw.imgData === 'string' ? raw.imgData : '';
    m.imgLen = typeof raw.imgLen === 'number' ? raw.imgLen : 0;
    m.imgSum = typeof raw.imgSum === 'number' ? raw.imgSum : 0;
    return m;
  } catch (err) {
    return undefined;
  }
}
