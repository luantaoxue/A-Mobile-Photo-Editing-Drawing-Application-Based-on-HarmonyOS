/**
 * @file CollabSession.ets
 * @brief 协同编辑会话层：房间管理、消息定序与转发、引擎桥接
 *
 * 角色分工：
 * - 房主（startHost）：基于 TcpHost 监听端口，是唯一的「定序者」——
 *   所有操作按到达顺序编号进历史（history）并广播全体，
 *   新成员加入时通过 WELCOME 回放全量历史实现中途加入；
 * - 成员（joinHost）：连接房主，HELLO/WELCOME 握手后进入会话；
 *   新增 / 擦除在本机乐观生效，全局类操作与撤销待房主广播回包生效。
 *
 * 消息类型与去重：
 * - OP 经 appliedOpIds 去重后按序应用（applyChain 串行化异步应用）；
 * - PRESENCE 为瞬态消息，房主即时转发、不入历史（成员端 80ms 节流）；
 * - ROSTER 驱动成员表；BYE 为离开通知；断线由 socket close/error 兜底。
 *
 * @author 鸿绘开发团队
 * @date 2026-11-28
 */

import { connection } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { EditorEngine } from '../model/EditorEngine';
import { TcpClient, TcpHost } from './TcpTransport';
import {
  CollabMessage, CollabMsgType, EditOp, PresencePayload, RoomMember,
  membersFromJson, membersToJson, msgFromJson, opFromJson, opToJson,
  opsFromJsonArray, opsToJsonArray, presenceFromJson, presenceToJson
} from './CollabTypes';

/** hilog 日志 domain。 */
const HH_DOMAIN: number = 0x0A01;
/** hilog 日志 tag。 */
const HH_TAG: string = 'HongHui';

/**
 * 获取本机局域网 IPv4 地址（供房主展示给成员连接）。
 *
 * 遍历全部活跃网络，取第一个非回环 IPv4 链路地址；
 * 获取失败或无可用地址时返回 ''（UI 提示用户手动查看）。
 *
 * @returns IPv4 点分字符串；不可用时返回 ''
 */
export async function getLocalIp(): Promise<string> {
  try {
    const nets: Array<connection.NetHandle> = await connection.getAllNets();
    for (let i: number = 0; i < nets.length; i++) {
      const prop: connection.ConnectionProperties = await connection.getConnectionProperties(nets[i]);
      const addrs: Array<connection.LinkAddress> = prop.linkAddresses;
      for (let j: number = 0; j < addrs.length; j++) {
        let ip: string = addrs[j].address.address;
        // 链路地址可能带 CIDR 前缀（如 192.168.1.2/24），截掉
        const slash: number = ip.indexOf('/');
        if (slash >= 0) {
          ip = ip.substring(0, slash);
        }
        if (ip.indexOf('.') > 0 && !ip.startsWith('127.')) {
          return ip;
        }
      }
    }
  } catch (err) {
    const e: BusinessError = err as BusinessError;
    hilog.warn(HH_DOMAIN, HH_TAG, 'getLocalIp fail: %{public}s', e.message);
  }
  return '';
}

/**
 * 计算字符串的字符码总和（底图 Base64 完整性校验用）。
 *
 * 8MB 图片的 Base64 约 1100 万字符，求和结果远小于 2^53，
 * 双精度浮点可精确表示，无需取模。
 *
 * @param s 待校验字符串
 * @returns 全部字符码之和
 */
function b64Sum(s: string): number {
  let sum: number = 0;
  for (let i: number = 0; i < s.length; i++) {
    sum += s.charCodeAt(i);
  }
  return sum;
}

/**
 * 协同编辑会话。
 *
 * 一个会话实例同时只承载一个房间（房主或成员），
 * 通过回调向 UI 同步成员表、状态提示与被动断开事件。
 */
export class CollabSession {
  /** 房间人数上限（与 MEMBER_COLORS 调色板数量一致）。 */
  private static readonly MAX_MEMBERS: number = 8;
  /** 瞬态在线状态外发最小间隔（ms）。 */
  private static readonly PRESENCE_INTERVAL: number = 80;
  /** 底图同步分块大小（Base64 字符数；32KB 规避传输层 64KB 边界，且 ≪ 单帧 8MB 上限）。 */
  private static readonly IMG_CHUNK: number = 32 * 1024;
  /** 底图同步校验失败后的最大重发请求次数（超过则放弃并保留本机画布）。 */
  private static readonly IMG_MAX_RETRY: number = 3;

  /** 绑定的编辑引擎（会话期间不变）。 */
  private engine: EditorEngine | undefined = undefined;
  /** 本机是否房主。 */
  private isHost: boolean = false;
  /** 会话是否进行中。 */
  private active: boolean = false;
  /** 本机用户标识。 */
  private userId: string = '';
  /** 本机昵称。 */
  private userName: string = '';
  /** 本机颜色序号。 */
  private colorIndex: number = -1;
  /** 房主传输层（房主角色时有效）。 */
  private host: TcpHost | undefined = undefined;
  /** 成员传输层（成员角色时有效）。 */
  private client: TcpClient | undefined = undefined;
  /** 成员表（含自身，房主维护真源）。 */
  private members: RoomMember[] = [];
  /** 已应用操作标识表（回包 / 重复消息去重）。 */
  private appliedOpIds: Set<string> = new Set();
  /** 房主侧全量操作历史（定序真源 + 新成员回放）。 */
  private history: EditOp[] = [];
  /** 远端操作异步应用链（保证按定序顺序执行）。 */
  private applyChain: Promise<void> = Promise.resolve();
  /** 房主侧 userId → 最新连接标识映射（重连时区分新旧连接）。 */
  private userConn: Map<string, string> = new Map();
  /** 在线状态过期检查定时器 id。 */
  private tickTimer: number = -1;
  /** 上次瞬态状态外发时间戳（节流基准）。 */
  private lastPresenceSent: number = 0;
  /** 节流期间暂存的最新瞬态状态。 */
  private pendingPresence: PresencePayload | undefined = undefined;
  /** 节流刷新定时器 id。 */
  private presenceFlushTimer: number = -1;
  /** 加入握手的成功回调（等待 WELCOME 期间有效）。 */
  private welcomeWaiter: (() => void) | undefined = undefined;
  /** 加入握手的失败回调。 */
  private welcomeRejecter: ((e: Error) => void) | undefined = undefined;
  /** 成员端：底图同步进行中（IMG 接收 / 解码安装期间）。 */
  private imgBusy: boolean = false;
  /** 成员端：已收到的底图分块（Base64 文本，按到达顺序存放）。 */
  private imgChunks: string[] = [];
  /** 成员端：底图分块总数。 */
  private imgTotal: number = 0;
  /** 成员端：已收到的底图分块数。 */
  private imgGot: number = 0;
  /** 成员端：底图同步期间暂存的房主消息（安装完成后按序重放）。 */
  private pendingMsgs: string[] = [];
  /** 成员端：底图同步校验失败已请求的重发次数。 */
  private imgRetry: number = 0;

  /** 成员表变化回调（含自身；UI 刷新协作者条）。 */
  onMembersChanged: (members: RoomMember[]) => void = (members: RoomMember[]) => {};
  /** 会话事件提示回调（加入 / 离开 / 网络错误；UI toast）。 */
  onStatus: (msg: string) => void = (msg: string) => {};
  /** 会话被动结束回调（房主结束 / 连接断开；用户主动 leave 不触发）。 */
  onClosed: (reason: string) => void = (reason: string) => {};

  /**
   * 会话是否进行中。
   *
   * @returns 进行中返回 true
   */
  isActive(): boolean {
    return this.active;
  }

  /**
   * 获取成员表副本。
   *
   * @returns 成员数组（与内部列表无共享引用）
   */
  getMembers(): RoomMember[] {
    return this.copyMembers();
  }

  /**
   * 绑定引擎并接管本机操作 / 瞬态状态回调。
   *
   * @param engine 编辑引擎
   */
  private bindEngine(engine: EditorEngine): void {
    this.engine = engine;
    engine.onOp = (op: EditOp): void => {
      this.handleLocalOp(op);
    };
    engine.onPresenceOut = (p: PresencePayload): void => {
      this.handlePresenceOut(p);
    };
  }

  /**
   * 以房主身份创建房间。
   *
   * 监听端口、把本机登记为 0 号成员并进入协同模式；
   * 返回本机局域网 IP（可能为 ''，UI 需兜底提示）。
   *
   * @param engine 编辑引擎
   * @param name   本机昵称
   * @param port   监听端口
   * @returns 本机 IPv4；获取失败返回 ''
   * @throws Error 端口监听失败时抛出
   */
  async startHost(engine: EditorEngine, name: string, port: number): Promise<string> {
    if (this.active) {
      throw new Error('已在协同会话中');
    }
    this.bindEngine(engine);
    this.isHost = true;
    this.userId = util.generateRandomUUID();
    this.userName = name;
    this.colorIndex = 0;
    const h: TcpHost = new TcpHost();
    h.onClientMessage = (connId: string, msg: string): void => {
      this.handleClientMessage(connId, msg);
    };
    h.onClientDisconnected = (connId: string, userId: string): void => {
      this.handleClientDisconnected(connId, userId);
    };
    h.onServerError = (msg: string): void => {
      this.onStatus('网络错误：' + msg);
    };
    try {
      await h.start(port);
    } catch (err) {
      const e: BusinessError = err as BusinessError;
      hilog.error(HH_DOMAIN, HH_TAG, 'startHost listen fail: %{public}s', e.message);
      throw new Error('无法监听端口 ' + port.toString() + '，请重试');
    }
    this.host = h;
    const self: RoomMember = new RoomMember();
    self.userId = this.userId;
    self.userName = name;
    self.colorIndex = 0;
    self.isHost = true;
    this.members = [self];
    this.active = true;
    engine.setCollabMode(true, true, this.userId, name);
    this.startTimers();
    this.onMembersChanged(this.copyMembers());
    const ip: string = await getLocalIp();
    hilog.info(HH_DOMAIN, HH_TAG, 'startHost ok, ip=%{public}s', ip);
    return ip;
  }

  /**
   * 以成员身份加入房主房间。
   *
   * 流程：TCP 连接 → 发送 HELLO → 等待底图同步（IMG）与
   * WELCOME（15 秒超时，含房主图片打包 / 传输时间）→
   * 记录颜色序号 / 成员表 → 回放全量操作历史 → 进入协同模式。
   *
   * @param engine 编辑引擎
   * @param name   本机昵称
   * @param hostIp 房主 IP
   * @param port   房主端口
   * @throws Error 连接失败或握手超时时抛出
   */
  async joinHost(engine: EditorEngine, name: string, hostIp: string, port: number): Promise<void> {
    if (this.active) {
      throw new Error('已在协同会话中');
    }
    this.bindEngine(engine);
    this.isHost = false;
    this.userId = util.generateRandomUUID();
    this.userName = name;
    const cl: TcpClient = new TcpClient();
    cl.onMessage = (msg: string): void => {
      this.handleHostMessage(msg);
    };
    cl.onClosed = (): void => {
      this.handleClosed('与房主的连接已断开');
    };
    try {
      await cl.connect(hostIp, port, 6000);
    } catch (err) {
      const e: BusinessError = err as BusinessError;
      hilog.error(HH_DOMAIN, HH_TAG, 'joinHost connect fail: %{public}s', e.message);
      cl.close();
      throw new Error('无法连接 ' + hostIp + ':' + port.toString() + '，请确认同一网络与房主 IP');
    }
    this.client = cl;
    // 等待 WELCOME 的 Promise（由 handleWelcome 兑现）
    const waitPromise: Promise<void> = new Promise<void>((resolve, reject) => {
      this.welcomeWaiter = (): void => {
        resolve();
      };
      this.welcomeRejecter = (e: Error): void => {
        reject(e);
      };
    });
    const timeoutId: number = setTimeout((): void => {
      if (this.welcomeRejecter !== undefined) {
        const rej: (e: Error) => void = this.welcomeRejecter;
        this.welcomeWaiter = undefined;
        this.welcomeRejecter = undefined;
        rej(new Error('加入协同超时，请确认房主已创建房间'));
      }
    }, 15000);
    // 发送入会申请
    const hello: CollabMessage = new CollabMessage();
    hello.t = CollabMsgType.HELLO;
    hello.userId = this.userId;
    hello.userName = name;
    cl.send(JSON.stringify(hello));
    try {
      await waitPromise;
    } catch (err) {
      this.cleanupTransport();
      const e: BusinessError = err as BusinessError;
      throw new Error(e.message);
    } finally {
      clearTimeout(timeoutId);
      this.welcomeWaiter = undefined;
      this.welcomeRejecter = undefined;
    }
    hilog.info(HH_DOMAIN, HH_TAG, 'joinHost ok, color=%{public}d', this.colorIndex);
  }

  /**
   * 主动离开会话（房主离开即结束房间并广播 BYE）。
   *
   * 幂等；离开后画布保留已有编辑内容，仅退出协同模式。
   */
  leave(): void {
    // 正在加入中：直接取消
    if (this.welcomeRejecter !== undefined) {
      const rej: (e: Error) => void = this.welcomeRejecter;
      this.welcomeWaiter = undefined;
      this.welcomeRejecter = undefined;
      rej(new Error('已取消加入协同'));
    }
    if (!this.active) {
      this.cleanupTransport();
      return;
    }
    this.active = false;
    // 通知对端离开
    const bye: CollabMessage = new CollabMessage();
    bye.t = CollabMsgType.BYE;
    bye.userId = this.userId;
    bye.userName = this.userName;
    if (this.isHost && this.host !== undefined) {
      this.host.broadcast(JSON.stringify(bye));
    } else if (this.client !== undefined) {
      this.client.send(JSON.stringify(bye));
    }
    this.stopTimers();
    const eng: EditorEngine | undefined = this.engine;
    if (eng !== undefined) {
      eng.setCollabMode(false, false, '', '');
    }
    if (this.isHost) {
      // 房主：延迟关闭服务器，让 BYE 先送达各成员
      const h: TcpHost | undefined = this.host;
      this.host = undefined;
      setTimeout((): void => {
        if (h !== undefined) {
          h.close();
        }
      }, 400);
    }
    this.cleanupTransport();
    this.members = [];
    this.onMembersChanged(this.copyMembers());
    hilog.info(HH_DOMAIN, HH_TAG, 'session left');
  }

  // ==================== 房主侧消息处理 ====================

  /**
   * 房主收到成员消息的分发入口。
   *
   * @param connId 来源连接标识
   * @param json   帧文本
   */
  private handleClientMessage(connId: string, json: string): void {
    const m: CollabMessage | undefined = msgFromJson(json);
    if (m === undefined) {
      return;
    }
    if (m.t === CollabMsgType.HELLO) {
      this.acceptMember(connId, m);
      return;
    }
    if (m.t === CollabMsgType.OP) {
      this.hostHandleOp(m);
      return;
    }
    if (m.t === CollabMsgType.PRESENCE) {
      // 即时转发其他成员（带宽由成员端 80ms 节流控制），并本地渲染
      if (this.host !== undefined) {
        this.host.broadcast(json, connId);
      }
      const eng: EditorEngine | undefined = this.engine;
      if (eng !== undefined && m.userId.length > 0) {
        eng.updateRemotePresence(m.userId, m.userName, m.colorIndex, presenceFromJson(m.presence));
      }
      return;
    }
    if (m.t === CollabMsgType.RESYNC) {
      this.resendBaseImage(connId);
      return;
    }
    if (m.t === CollabMsgType.BYE) {
      this.memberLeft(connId, m.userId, m.userName);
      return;
    }
  }

  /**
   * 处理成员入会申请（HELLO）。
   *
   * 房间满员时静默关闭连接；重连成员复用原颜色序号；
   * 同步完成成员表簿记后转入异步接纳流程
   * （先分块同步房主底图，再发 WELCOME 与 ROSTER）。
   *
   * @param connId 来源连接标识
   * @param m      HELLO 消息
   */
  private acceptMember(connId: string, m: CollabMessage): void {
    const uid: string = m.userId;
    if (uid.length === 0 || this.engine === undefined || this.host === undefined) {
      return;
    }
    if (this.members.length >= CollabSession.MAX_MEMBERS) {
      hilog.warn(HH_DOMAIN, HH_TAG, 'room full, reject uid=%{public}s', uid);
      this.host.closeConn(connId);
      return;
    }
    // 重连成员复用原颜色序号；新成员按入会顺序分配
    let colorIdx: number = -1;
    for (let i: number = 0; i < this.members.length; i++) {
      if (this.members[i].userId === uid) {
        colorIdx = this.members[i].colorIndex;
        break;
      }
    }
    if (colorIdx < 0) {
      colorIdx = this.members.length;
    }
    const kept: RoomMember[] = [];
    for (let i: number = 0; i < this.members.length; i++) {
      if (this.members[i].userId !== uid) {
        kept.push(this.members[i]);
      }
    }
    const mem: RoomMember = new RoomMember();
    mem.userId = uid;
    mem.userName = m.userName;
    mem.colorIndex = colorIdx;
    mem.isHost = false;
    kept.push(mem);
    this.members = kept;
    this.userConn.set(uid, connId);
    this.host.setConnUser(connId, uid);
    this.finishAcceptAsync(connId, uid, m.userName, colorIdx);
  }

  /**
   * 异步接纳成员：先分块同步房主底图（IMG），再发送 WELCOME
   * （颜色 + 成员表 + 全量历史）并广播 ROSTER。
   *
   * WELCOME 的历史快照在底图发送完成后构建，期间产生的操作
   * 自然包含在回放中；成员端对底图同步期间提前到达的操作经
   * appliedOpIds 去重，不会重复应用。
   *
   * @param connId   来源连接标识
   * @param uid      成员用户标识
   * @param name     成员昵称
   * @param colorIdx 分配的颜色序号
   */
  private async finishAcceptAsync(connId: string, uid: string, name: string, colorIdx: number): Promise<void> {
    if (this.host === undefined) {
      return;
    }
    try {
      await this.sendBaseImage(connId);
    } catch (err) {
      const e: BusinessError = err as BusinessError;
      hilog.error(HH_DOMAIN, HH_TAG, 'send base image fail: %{public}s', e.message);
    }
    if (this.host === undefined) {
      return; // 底图发送期间房间已关闭
    }
    // WELCOME：颜色序号 + 成员表 + 全量操作历史（中途加入回放）
    const w: CollabMessage = new CollabMessage();
    w.t = CollabMsgType.WELCOME;
    w.userId = uid;
    w.userName = this.userName;
    w.colorIndex = colorIdx;
    w.members = membersToJson(this.members);
    w.history = opsToJsonArray(this.history);
    this.host.sendTo(connId, JSON.stringify(w));
    this.broadcastRoster();
    this.onMembersChanged(this.copyMembers());
    this.onStatus((name.length > 0 ? name : '协作者') + ' 加入了协同');
    hilog.info(HH_DOMAIN, HH_TAG, 'member joined, color=%{public}d', colorIdx);
  }

  /**
   * 把房主当前底图（原始像素图的 JPEG 编码）分块发送给指定成员。
   *
   * 未加载底图时跳过（成员保留本机画布）；数据整体 Base64 后
   * 按 IMG_CHUNK 字符切片，每片独立成帧，TCP 保证按序到达。
   *
   * @param connId 目标连接标识
   * @throws Error 底图打包失败时抛出
   */
  private async sendBaseImage(connId: string): Promise<void> {
    const eng: EditorEngine | undefined = this.engine;
    const h: TcpHost | undefined = this.host;
    if (eng === undefined || h === undefined) {
      return;
    }
    if (!eng.hasBaseImage()) {
      hilog.info(HH_DOMAIN, HH_TAG, 'host has no base image, skip image sync');
      return;
    }
    const jpeg: ArrayBuffer = await eng.exportBaseJpeg();
    const helper: util.Base64Helper = new util.Base64Helper();
    const b64: string = helper.encodeToStringSync(new Uint8Array(jpeg));
    // 完整性校验数据随每个分块下发：成员端逐块验长、整体验总长与求和
    const imgLen: number = b64.length;
    const imgSum: number = b64Sum(b64);
    const total: number = Math.ceil(imgLen / CollabSession.IMG_CHUNK);
    for (let i: number = 0; i < total; i++) {
      const start: number = i * CollabSession.IMG_CHUNK;
      const end: number = Math.min(start + CollabSession.IMG_CHUNK, imgLen);
      const msg: CollabMessage = new CollabMessage();
      msg.t = CollabMsgType.IMG;
      msg.imgIndex = i;
      msg.imgTotal = total;
      msg.imgLen = imgLen;
      msg.imgSum = imgSum;
      msg.imgData = b64.substring(start, end);
      h.sendTo(connId, JSON.stringify(msg));
    }
    hilog.info(HH_DOMAIN, HH_TAG, 'base image sent, chunks=%{public}d, bytes=%{public}d, sum=%{public}d',
      total, jpeg.byteLength, imgSum);
  }

  /**
   * 成员请求重发底图（RESYNC）：重新打包发送一次。
   *
   * 成员端校验失败最多请求 IMG_MAX_RETRY 次，重发总量有上界；
   * 重发流仍以分块 0 开头，成员端按序重新接收并校验。
   *
   * @param connId 请求重发的成员连接标识
   */
  private async resendBaseImage(connId: string): Promise<void> {
    hilog.warn(HH_DOMAIN, HH_TAG, 'img resync requested by %{public}s', connId);
    try {
      await this.sendBaseImage(connId);
    } catch (err) {
      const e: BusinessError = err as BusinessError;
      hilog.error(HH_DOMAIN, HH_TAG, 'resend base image fail: %{public}s', e.message);
    }
  }

  /**
   * 房主定序成员提交的操作：去重 → 记入历史 → 广播全体 → 本机应用。
   *
   * 广播包含提交者本人（成员依赖回包应用延迟类操作）。
   *
   * @param m OP 消息
   */
  private hostHandleOp(m: CollabMessage): void {
    const op: EditOp | undefined = opFromJson(m.op);
    if (op === undefined) {
      return;
    }
    if (this.appliedOpIds.has(op.opId)) {
      return;
    }
    this.appliedOpIds.add(op.opId);
    this.history.push(op);
    const out: CollabMessage = new CollabMessage();
    out.t = CollabMsgType.OP;
    out.op = opToJson(op);
    if (this.host !== undefined) {
      this.host.broadcast(JSON.stringify(out));
    }
    this.enqueueApply(op);
  }

  /**
   * 成员主动离开（收到 BYE）：移除成员并广播 ROSTER。
   *
   * @param connId 来源连接标识
   * @param uid    成员用户标识
   * @param name   成员昵称
   */
  private memberLeft(connId: string, uid: string, name: string): void {
    const latest: string | undefined = this.userConn.get(uid);
    if (latest !== undefined && latest !== connId) {
      return; // 重连后旧连接的滞后消息
    }
    this.userConn.delete(uid);
    if (this.host !== undefined) {
      this.host.closeConn(connId);
    }
    this.removeMember(uid);
    this.onStatus((name.length > 0 ? name : '协作者') + ' 离开了协同');
  }

  /**
   * 成员连接断开（close / error 兜底）。
   *
   * @param connId 断开的连接标识
   * @param userId 该连接最后已知的用户标识
   */
  private handleClientDisconnected(connId: string, userId: string): void {
    if (userId.length === 0) {
      return; // 未打招呼的连接断开，无需处理
    }
    const latest: string | undefined = this.userConn.get(userId);
    if (latest !== undefined && latest !== connId) {
      return; // 重连后旧连接断开
    }
    let memberExists: boolean = false;
    for (let i: number = 0; i < this.members.length; i++) {
      if (this.members[i].userId === userId) {
        memberExists = true;
        break;
      }
    }
    if (!memberExists) {
      return; // 已被 BYE 流程移除
    }
    this.userConn.delete(userId);
    this.removeMember(userId);
    this.onStatus('有协作者断开了连接');
  }

  /**
   * 从成员表移除指定成员：清除画布在线状态、广播 ROSTER、通知 UI。
   *
   * @param uid 成员用户标识
   */
  private removeMember(uid: string): void {
    const kept: RoomMember[] = [];
    let removed: boolean = false;
    for (let i: number = 0; i < this.members.length; i++) {
      if (this.members[i].userId === uid) {
        removed = true;
      } else {
        kept.push(this.members[i]);
      }
    }
    if (!removed) {
      return;
    }
    this.members = kept;
    const eng: EditorEngine | undefined = this.engine;
    if (eng !== undefined) {
      eng.removeRemoteUser(uid);
    }
    this.broadcastRoster();
    this.onMembersChanged(this.copyMembers());
  }

  /**
   * 向全体成员广播成员表（ROSTER）。
   */
  private broadcastRoster(): void {
    if (this.host === undefined) {
      return;
    }
    const m: CollabMessage = new CollabMessage();
    m.t = CollabMsgType.ROSTER;
    m.members = membersToJson(this.members);
    this.host.broadcast(JSON.stringify(m));
  }

  // ==================== 成员侧消息处理 ====================

  /**
   * 成员收到房主消息的分发入口。
   *
   * 底图同步（IMG）期间到达的其他消息按原顺序暂存，
   * 待底图安装完成后统一重放：既不丢失 WELCOME 之后的
   * 操作，也避免在旧画布上提前生效后被换图重置。
   *
   * @param json 帧文本
   */
  private handleHostMessage(json: string): void {
    const m: CollabMessage | undefined = msgFromJson(json);
    if (m === undefined) {
      return;
    }
    if (m.t === CollabMsgType.IMG) {
      this.handleImgChunk(m);
      return;
    }
    if (this.imgBusy) {
      this.pendingMsgs.push(json);
      return;
    }
    this.dispatchHostMessage(m);
  }

  /**
   * 房主消息的实际处理（无需底图同步或同步已完成）。
   *
   * @param m 房主消息
   */
  private dispatchHostMessage(m: CollabMessage): void {
    const eng: EditorEngine | undefined = this.engine;
    if (m.t === CollabMsgType.WELCOME) {
      this.handleWelcome(m);
      return;
    }
    if (m.t === CollabMsgType.ROSTER) {
      this.handleRoster(m);
      return;
    }
    if (m.t === CollabMsgType.OP) {
      const op: EditOp | undefined = opFromJson(m.op);
      if (op === undefined) {
        return;
      }
      if (this.appliedOpIds.has(op.opId)) {
        return;
      }
      this.appliedOpIds.add(op.opId);
      this.enqueueApply(op);
      return;
    }
    if (m.t === CollabMsgType.PRESENCE) {
      if (eng !== undefined && m.userId.length > 0) {
        eng.updateRemotePresence(m.userId, m.userName, m.colorIndex, presenceFromJson(m.presence));
      }
      return;
    }
    if (m.t === CollabMsgType.BYE) {
      this.handleClosed('房主已结束协同');
      return;
    }
  }

  /**
   * 处理入会应答（WELCOME）。
   *
   * 仅在等待握手时接受（超时后到达的 WELCOME 忽略）：
   * 记录颜色序号与成员表，回放全量历史，进入协同模式并兑现加入 Promise。
   *
   * @param m WELCOME 消息
   */
  private handleWelcome(m: CollabMessage): void {
    if (this.active || this.welcomeWaiter === undefined) {
      return;
    }
    this.colorIndex = m.colorIndex >= 0 ? m.colorIndex : 1;
    this.members = membersFromJson(m.members);
    const eng: EditorEngine | undefined = this.engine;
    if (eng !== undefined) {
      eng.setCollabMode(true, false, this.userId, this.userName);
      const ops: EditOp[] = opsFromJsonArray(m.history);
      for (let i: number = 0; i < ops.length; i++) {
        // 底图同步期间已提前应用的操作跳过（分块先于 WELCOME 到达的竞态）
        if (!this.appliedOpIds.has(ops[i].opId)) {
          this.appliedOpIds.add(ops[i].opId);
          this.enqueueApply(ops[i]);
        }
      }
    }
    this.active = true;
    this.startTimers();
    this.onMembersChanged(this.copyMembers());
    const waiter: (() => void) | undefined = this.welcomeWaiter;
    this.welcomeWaiter = undefined;
    this.welcomeRejecter = undefined;
    if (waiter !== undefined) {
      waiter();
    }
  }

  /**
   * 处理成员表更新（ROSTER）：清除已离开成员的画布在线状态并刷新 UI。
   *
   * @param m ROSTER 消息
   */
  private handleRoster(m: CollabMessage): void {
    const next: RoomMember[] = membersFromJson(m.members);
    const eng: EditorEngine | undefined = this.engine;
    for (let i: number = 0; i < this.members.length; i++) {
      const uid: string = this.members[i].userId;
      let found: boolean = false;
      for (let j: number = 0; j < next.length; j++) {
        if (next[j].userId === uid) {
          found = true;
          break;
        }
      }
      if (!found && eng !== undefined) {
        eng.removeRemoteUser(uid);
      }
    }
    this.members = next;
    this.onMembersChanged(this.copyMembers());
  }

  // ==================== 成员端底图同步 ====================

  /**
   * 处理房主底图分块（IMG）。
   *
   * 首块（下标 0）重置接收缓冲并进入同步态；逐块校验长度
   * （非末块恒为 IMG_CHUNK，末块为总长补齐值），收齐后整体
   * 校验总字符数与字符码求和，全部通过才交给解码安装；
   * 任一校验失败请求房主重发（最多 IMG_MAX_RETRY 次）。
   * 非加入握手中到达的游离分块直接丢弃，防止滞后重发流在
   * 已进入协同模式后误触发全量重置。
   * TCP 保证分块按发送顺序到达。
   *
   * @param m IMG 消息
   */
  private handleImgChunk(m: CollabMessage): void {
    if (!this.imgBusy && this.welcomeWaiter === undefined) {
      hilog.warn(HH_DOMAIN, HH_TAG, 'stale img chunk dropped, idx=%{public}d', m.imgIndex);
      return;
    }
    if (m.imgIndex === 0) {
      this.imgChunks = [];
      this.imgTotal = m.imgTotal;
      this.imgGot = 0;
      this.imgBusy = true;
      this.onStatus('正在同步房主图片...');
      hilog.info(HH_DOMAIN, HH_TAG, 'img sync start, chunks=%{public}d', m.imgTotal);
    }
    if (!this.imgBusy) {
      return; // 缺失首块的残片，丢弃
    }
    // 逐块长度校验：任一分块异常立即请求重发，避免拼出坏图
    if (m.imgLen > 0 && this.imgTotal > 0) {
      const expect: number = m.imgIndex < this.imgTotal - 1 ? CollabSession.IMG_CHUNK
        : m.imgLen - (this.imgTotal - 1) * CollabSession.IMG_CHUNK;
      if (m.imgData.length !== expect) {
        hilog.error(HH_DOMAIN, HH_TAG, 'img chunk %{public}d bad length %{public}d, expect %{public}d',
          m.imgIndex, m.imgData.length, expect);
        this.requestImgResync();
        return;
      }
    }
    this.imgChunks.push(m.imgData);
    this.imgGot++;
    if (this.imgGot >= this.imgTotal) {
      const all: string = this.imgChunks.join('');
      // 整体校验：总字符数 + 字符码求和（双保险，覆盖等长内容损坏）
      if (m.imgLen > 0 && (all.length !== m.imgLen || b64Sum(all) !== m.imgSum)) {
        hilog.error(HH_DOMAIN, HH_TAG, 'img verify fail: len %{public}d/%{public}d, sum %{public}d/%{public}d',
          all.length, m.imgLen, b64Sum(all), m.imgSum);
        this.requestImgResync();
        return;
      }
      this.imgRetry = 0;
      this.imgChunks = [];
      this.installSyncedImage(all);
    }
  }

  /**
   * 底图校验失败：请求房主重发（RESYNC）。
   *
   * 清空已收分块、保持同步态（暂存队列继续工作），最多请求
   * IMG_MAX_RETRY 次；超过上限放弃同步——退出同步态、提示
   * 保留本机画布并重放暂存消息（WELCOME 照常生效）。
   */
  private requestImgResync(): void {
    let lens: string = '';
    for (let i: number = 0; i < this.imgChunks.length; i++) {
      if (i > 0) {
        lens += ',';
      }
      lens += this.imgChunks[i].length.toString();
    }
    this.imgChunks = [];
    this.imgTotal = 0;
    this.imgGot = 0;
    this.imgRetry++;
    if (this.imgRetry > CollabSession.IMG_MAX_RETRY || this.client === undefined) {
      hilog.error(HH_DOMAIN, HH_TAG, 'img sync give up, retries=%{public}d, chunk lens=[%{public}s]',
        this.imgRetry - 1, lens);
      this.imgBusy = false;
      this.imgRetry = 0;
      this.onStatus('图片同步失败，已保留本机画布');
      this.drainPendingMsgs();
      return;
    }
    hilog.warn(HH_DOMAIN, HH_TAG, 'img resync #%{public}d, chunk lens=[%{public}s]', this.imgRetry, lens);
    this.onStatus('图片同步异常，正在重试...');
    const out: CollabMessage = new CollabMessage();
    out.t = CollabMsgType.RESYNC;
    this.client.send(JSON.stringify(out));
  }

  /**
   * 解码并安装房主同步的底图（全量重置本机画布）。
   *
   * 此时本机尚未进入协同模式（WELCOME 还在暂存队列中），
   * 全量重置不会冲掉已回放的操作；失败时保留成员本机
   * 画布继续加入流程。无论成败都退出同步态并重放暂存消息。
   *
   * @param b64 底图 JPEG 的 Base64 文本
   */
  private async installSyncedImage(b64: string): Promise<void> {
    try {
      const eng: EditorEngine | undefined = this.engine;
      if (eng !== undefined && this.client !== undefined) {
        const helper: util.Base64Helper = new util.Base64Helper();
        const bytes: Uint8Array = helper.decodeSync(b64);
        // Uint8Array.buffer 的类型是 ArrayBufferLike，显式拷入 ArrayBuffer 以满足严格类型
        const buf: ArrayBuffer = new ArrayBuffer(bytes.byteLength);
        new Uint8Array(buf).set(bytes);
        await eng.loadImageFromBuffer(buf);
        hilog.info(HH_DOMAIN, HH_TAG, 'image synced, bytes=%{public}d', bytes.byteLength);
        this.onStatus('房主图片已同步');
      }
    } catch (err) {
      const e: BusinessError = err as BusinessError;
      hilog.error(HH_DOMAIN, HH_TAG, 'install synced image fail: %{public}s', e.message);
      this.onStatus('图片同步失败，已保留本机画布');
    } finally {
      this.imgBusy = false;
      this.imgTotal = 0;
      this.imgGot = 0;
      this.drainPendingMsgs();
    }
  }

  /** 底图安装完成后按原到达顺序重放暂存的房主消息。 */
  private drainPendingMsgs(): void {
    if (this.pendingMsgs.length === 0) {
      return;
    }
    const q: string[] = this.pendingMsgs;
    this.pendingMsgs = [];
    for (let i: number = 0; i < q.length; i++) {
      this.handleHostMessage(q[i]);
    }
  }

  // ==================== 本机外发处理 ====================

  /**
   * 本机产生协同操作（引擎 onOp）。
   *
   * 房主：去重后记入历史并广播全体（本机已即时生效）。
   * 成员：发给房主（ADD / ERASE 已乐观生效；延迟类操作待回包生效）。
   *
   * @param op 本机操作
   */
  private handleLocalOp(op: EditOp): void {
    if (!this.active) {
      return;
    }
    if (this.isHost) {
      if (this.appliedOpIds.has(op.opId)) {
        return;
      }
      this.appliedOpIds.add(op.opId);
      this.history.push(op);
      if (this.host !== undefined) {
        const out: CollabMessage = new CollabMessage();
        out.t = CollabMsgType.OP;
        out.op = opToJson(op);
        this.host.broadcast(JSON.stringify(out));
      }
      return;
    }
    if (this.client !== undefined) {
      const out: CollabMessage = new CollabMessage();
      out.t = CollabMsgType.OP;
      out.op = opToJson(op);
      this.client.send(JSON.stringify(out));
    }
  }

  /**
   * 本机瞬态在线状态外发（引擎 onPresenceOut）。
   *
   * 以 PRESENCE_INTERVAL 节流：间隔不足时暂存最新状态并定时补发，
   * 保证远端在节流窗口结束后总能看到最终状态（光标抬起 / 草稿清除）。
   *
   * @param p 瞬态状态
   */
  private handlePresenceOut(p: PresencePayload): void {
    if (!this.active) {
      return;
    }
    const now: number = Date.now();
    if (now - this.lastPresenceSent >= CollabSession.PRESENCE_INTERVAL) {
      this.lastPresenceSent = now;
      this.pendingPresence = undefined;
      this.sendPresenceNow(p);
      return;
    }
    this.pendingPresence = p;
    if (this.presenceFlushTimer < 0) {
      this.presenceFlushTimer = setTimeout((): void => {
        this.flushPresence();
      }, CollabSession.PRESENCE_INTERVAL);
    }
  }

  /** 节流窗口结束后补发暂存的最新瞬态状态。 */
  private flushPresence(): void {
    this.presenceFlushTimer = -1;
    const p: PresencePayload | undefined = this.pendingPresence;
    if (p === undefined || !this.active) {
      return;
    }
    this.pendingPresence = undefined;
    this.lastPresenceSent = Date.now();
    this.sendPresenceNow(p);
  }

  /**
   * 构造并立即发送 PRESENCE 消息（房主广播全体 / 成员发房主）。
   *
   * @param p 瞬态状态
   */
  private sendPresenceNow(p: PresencePayload): void {
    const m: CollabMessage = new CollabMessage();
    m.t = CollabMsgType.PRESENCE;
    m.userId = this.userId;
    m.userName = this.userName;
    m.colorIndex = this.colorIndex;
    m.presence = presenceToJson(p);
    const json: string = JSON.stringify(m);
    if (this.isHost) {
      if (this.host !== undefined) {
        this.host.broadcast(json);
      }
    } else {
      if (this.client !== undefined) {
        this.client.send(json);
      }
    }
  }

  // ==================== 公共流程 ====================

  /**
   * 把远端操作排入异步应用链（保证按定序顺序执行，不阻塞收发）。
   *
   * @param op 待应用操作（已去重）
   */
  private enqueueApply(op: EditOp): void {
    const eng: EditorEngine | undefined = this.engine;
    if (eng === undefined) {
      return;
    }
    this.applyChain = this.applyChain.then(async (): Promise<void> => {
      await eng.applyRemoteOp(op);
    }).catch((err: BusinessError): void => {
      hilog.error(HH_DOMAIN, HH_TAG, 'applyRemoteOp fail: %{public}s', err.message);
    });
  }

  /**
   * 会话被动结束（收到房主 BYE / 连接断开）。
   *
   * 正在握手时转为加入失败；已激活时退出协同模式并通知 UI（画布保留）。
   *
   * @param reason 结束原因（UI 展示）
   */
  private handleClosed(reason: string): void {
    if (this.welcomeRejecter !== undefined) {
      const rej: (e: Error) => void = this.welcomeRejecter;
      this.welcomeWaiter = undefined;
      this.welcomeRejecter = undefined;
      rej(new Error(reason));
    }
    if (!this.active) {
      this.cleanupTransport();
      return;
    }
    this.active = false;
    this.stopTimers();
    const eng: EditorEngine | undefined = this.engine;
    if (eng !== undefined) {
      eng.setCollabMode(false, false, '', '');
    }
    this.cleanupTransport();
    this.members = [];
    this.onClosed(reason);
    hilog.info(HH_DOMAIN, HH_TAG, 'session closed: %{public}s', reason);
  }

  /** 关闭传输层并清空会话数据（幂等）。 */
  private cleanupTransport(): void {
    if (this.host !== undefined) {
      const h: TcpHost = this.host;
      this.host = undefined;
      h.close();
    }
    if (this.client !== undefined) {
      const c: TcpClient = this.client;
      this.client = undefined;
      c.close();
    }
    this.appliedOpIds.clear();
    this.history = [];
    this.pendingPresence = undefined;
    this.userConn.clear();
    // 复位底图同步状态（连接中断于同步途中时避免残留 imgBusy 阻塞下次加入）
    this.imgBusy = false;
    this.imgChunks = [];
    this.imgTotal = 0;
    this.imgGot = 0;
    this.imgRetry = 0;
    this.pendingMsgs = [];
  }

  /** 启动周期定时器（在线状态过期检查）。 */
  private startTimers(): void {
    this.tickTimer = setInterval((): void => {
      this.tickNow();
    }, 1000);
  }

  /** 周期任务：清理长时间未更新的远端在线状态显示。 */
  private tickNow(): void {
    const eng: EditorEngine | undefined = this.engine;
    if (eng !== undefined) {
      eng.tickPresence();
    }
  }

  /** 停止全部定时器（幂等）。 */
  private stopTimers(): void {
    if (this.tickTimer >= 0) {
      clearInterval(this.tickTimer);
      this.tickTimer = -1;
    }
    if (this.presenceFlushTimer >= 0) {
      clearTimeout(this.presenceFlushTimer);
      this.presenceFlushTimer = -1;
    }
  }

  /**
   * 成员表深拷贝（防止 UI 持有内部引用）。
   *
   * @returns 成员数组副本
   */
  private copyMembers(): RoomMember[] {
    const out: RoomMember[] = [];
    for (let i: number = 0; i < this.members.length; i++) {
      const c: RoomMember = new RoomMember();
      c.userId = this.members[i].userId;
      c.userName = this.members[i].userName;
      c.colorIndex = this.members[i].colorIndex;
      c.isHost = this.members[i].isHost;
      out.push(c);
    }
    return out;
  }
}
