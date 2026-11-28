/**
 * @file TcpTransport.ets
 * @brief 协同编辑的 TCP 传输层：分帧编解码、房主服务器与成员客户端封装
 *
 * 职责：
 * 1. 帧编解码（FrameCodec / encodeFrame）：TCP 为字节流协议，存在粘包与
 *    拆包问题，采用「4 字节大端长度前缀 + UTF-8 JSON 体」的分帧方案；
 * 2. 房主端（TcpHost）：基于 TCPSocketServer 监听端口，接受多个成员连接，
 *    提供按连接收发与广播能力；
 * 3. 成员端（TcpClient）：基于 TCPSocket 连接房主，提供收发与断线回调；
 * 4. 连接封装（HostConn）：持有成员 socket 强引用（防止被 GC 导致收不到
 *    回调）、独立解码器与关闭幂等保护。
 *
 * @author 鸿绘开发团队
 * @date 2026-11-28
 */

import { socket } from '@kit.NetworkKit';
import { buffer, util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

/** hilog 日志 domain。 */
const HH_DOMAIN: number = 0x0A01;
/** hilog 日志 tag。 */
const HH_TAG: string = 'HongHui';
/** 单帧长度上限（8MB）：超出视为协议异常，丢弃缓冲防止内存膨胀。 */
const MAX_FRAME: number = 8 * 1024 * 1024;

/**
 * 把 UTF-8 JSON 文本编码为带 4 字节大端长度前缀的帧。
 *
 * 长度按无符号 24 位上限约束在 MAX_FRAME 内；
 * 前缀用逐字节移位计算，避免符号位问题。
 *
 * @param msg JSON 文本
 * @returns 待发送的字节缓冲（前缀 + 体）
 */
export function encodeFrame(msg: string): ArrayBuffer {
  const enc: util.TextEncoder = new util.TextEncoder();
  const body: Uint8Array = enc.encodeInto(msg);
  const len: number = body.length;
  const out: Uint8Array = new Uint8Array(4 + len);
  out[0] = (len >>> 24) & 0xFF;
  out[1] = (len >>> 16) & 0xFF;
  out[2] = (len >>> 8) & 0xFF;
  out[3] = len & 0xFF;
  out.set(body, 4);
  return out.buffer;
}

/**
 * 帧解码器：累积 TCP 分片，按长度前缀切分出完整 JSON 文本。
 *
 * 每个连接独立持有一个实例；协议异常（超长帧）时清空缓冲自愈。
 */
export class FrameCodec {
  /** 累积缓冲（跨分片的未完整帧字节）。 */
  private buf: Uint8Array = new Uint8Array(0);

  /**
   * 喂入一个 TCP 分片，返回其中包含的全部完整帧文本。
   *
   * @param chunk socket message 回调给出的字节缓冲
   * @returns 完整 JSON 文本数组（可能为空）
   */
  push(chunk: ArrayBuffer): string[] {
    const incoming: Uint8Array = new Uint8Array(chunk);
    const merged: Uint8Array = new Uint8Array(this.buf.length + incoming.length);
    merged.set(this.buf, 0);
    merged.set(incoming, this.buf.length);
    this.buf = merged;
    const frames: string[] = [];
    while (this.buf.length >= 4) {
      // 4 字节大端长度前缀（逐字节计算避免符号位）
      const b0: number = this.buf[0];
      const b1: number = this.buf[1];
      const b2: number = this.buf[2];
      const b3: number = this.buf[3];
      const len: number = b0 * 16777216 + b1 * 65536 + b2 * 256 + b3;
      if (len <= 0 || len > MAX_FRAME) {
        hilog.error(HH_DOMAIN, HH_TAG, 'frame codec: bad length %{public}d, drop buffer', len);
        this.buf = new Uint8Array(0);
        return frames;
      }
      if (this.buf.length < 4 + len) {
        break;
      }
      const body: Uint8Array = this.buf.slice(4, 4 + len);
      this.buf = this.buf.slice(4 + len);
      frames.push(buffer.from(body.buffer).toString('utf-8'));
    }
    return frames;
  }
}

/**
 * 房主侧的单个成员连接封装。
 *
 * 强持有成员 socket（防止被 GC 导致收不到回调），
 * 绑定独立的帧解码器，close 幂等。
 */
export class HostConn {
  /** 连接标识（房主内唯一）。 */
  readonly id: string;
  /** 成员用户标识（收到 HELLO 后由会话回填；'' 表示尚未打招呼）。 */
  userId: string = '';
  private sock: socket.TCPSocketConnection;
  private codec: FrameCodec = new FrameCodec();
  private closed: boolean = false;
  /** 收到完整帧回调。 */
  onMessage: (msg: string) => void = (msg: string) => {};
  /** 连接断开回调（close / error 任一触发，保证至多一次）。 */
  onClosed: () => void = () => {};

  /**
   * 构造并绑定 socket 事件。
   *
   * @param id   连接标识
   * @param sock 已 accept 的成员连接（TCPSocketConnection）
   */
  constructor(id: string, sock: socket.TCPSocketConnection) {
    this.id = id;
    this.sock = sock;
    sock.on('message', (info: socket.SocketMessageInfo): void => {
      const msgs: string[] = this.codec.push(info.message);
      for (let i: number = 0; i < msgs.length; i++) {
        this.onMessage(msgs[i]);
      }
    });
    sock.on('close', (): void => {
      this.notifyClosed();
    });
    sock.on('error', (err: BusinessError): void => {
      hilog.warn(HH_DOMAIN, HH_TAG, 'host conn %{public}s error: %{public}s', this.id, err.message);
      this.notifyClosed();
    });
  }

  private notifyClosed(): void {
    if (this.closed) {
      return;
    }
    this.closed = true;
    this.onClosed();
  }

  /**
   * 发送一帧文本（已关闭时静默跳过；失败按断开处理）。
   *
   * @param msg JSON 文本
   */
  send(msg: string): void {
    if (this.closed) {
      return;
    }
    this.sock.send({ data: encodeFrame(msg) }).catch((err: BusinessError): void => {
      hilog.warn(HH_DOMAIN, HH_TAG, 'host conn %{public}s send fail: %{public}s', this.id, err.message);
      this.notifyClosed();
    });
  }

  /** 关闭连接（幂等）。 */
  close(): void {
    if (this.closed) {
      return;
    }
    this.closed = true;
    this.sock.close().catch((err: BusinessError): void => {
      hilog.warn(HH_DOMAIN, HH_TAG, 'host conn %{public}s close fail: %{public}s', this.id, err.message);
    });
  }
}

/**
 * 房主端 TCP 服务器：监听端口、管理多个成员连接、收发与广播。
 */
export class TcpHost {
  private server: socket.TCPSocketServer = socket.constructTCPSocketServerInstance();
  private conns: HostConn[] = [];
  private nextId: number = 1;
  /** 收到成员完整帧回调。 */
  onClientMessage: (connId: string, msg: string) => void = (connId: string, msg: string) => {};
  /** 成员连接断开回调（携带该连接最后已知的 userId）。 */
  onClientDisconnected: (connId: string, userId: string) => void = (connId: string, userId: string) => {};
  /** 服务器自身错误回调（监听失败等）。 */
  onServerError: (msg: string) => void = (msg: string) => {};

  /**
   * 开始监听端口。
   *
   * @param port 监听端口
   * @throws BusinessError 端口被占用或监听失败时抛出
   */
  async start(port: number): Promise<void> {
    await this.server.listen({ address: '0.0.0.0', port: port });
    this.server.on('connect', (client: socket.TCPSocketConnection): void => {
      this.accept(client);
    });
    this.server.on('error', (err: BusinessError): void => {
      hilog.error(HH_DOMAIN, HH_TAG, 'tcp server error: %{public}s', err.message);
      this.onServerError(err.message);
    });
    hilog.info(HH_DOMAIN, HH_TAG, 'tcp host listening on port %{public}d', port);
  }

  private accept(client: socket.TCPSocketConnection): void {
    const conn: HostConn = new HostConn('c' + this.nextId.toString(), client);
    this.nextId++;
    this.conns.push(conn);
    conn.onMessage = (msg: string): void => {
      this.onClientMessage(conn.id, msg);
    };
    conn.onClosed = (): void => {
      this.removeConn(conn.id);
    };
  }

  private removeConn(connId: string): void {
    const kept: HostConn[] = [];
    let uid: string = '';
    for (let i: number = 0; i < this.conns.length; i++) {
      if (this.conns[i].id === connId) {
        uid = this.conns[i].userId;
        this.conns[i].close();
      } else {
        kept.push(this.conns[i]);
      }
    }
    this.conns = kept;
    this.onClientDisconnected(connId, uid);
  }

  /**
   * 回填连接的用户标识（收到 HELLO 后调用）。
   *
   * @param connId 连接标识
   * @param userId 用户标识
   */
  setConnUser(connId: string, userId: string): void {
    for (let i: number = 0; i < this.conns.length; i++) {
      if (this.conns[i].id === connId) {
        this.conns[i].userId = userId;
        return;
      }
    }
  }

  /**
   * 向全部（或除指定连接外的）成员广播一帧文本。
   *
   * @param msg            JSON 文本
   * @param excludeConnId  排除的连接标识（转发来源连接时使用；缺省广播全体）
   */
  broadcast(msg: string, excludeConnId?: string): void {
    for (let i: number = 0; i < this.conns.length; i++) {
      const c: HostConn = this.conns[i];
      if (excludeConnId !== undefined && c.id === excludeConnId) {
        continue;
      }
      c.send(msg);
    }
  }

  /**
   * 向指定连接发送一帧文本。
   *
   * @param connId 连接标识
   * @param msg    JSON 文本
   */
  sendTo(connId: string, msg: string): void {
    for (let i: number = 0; i < this.conns.length; i++) {
      if (this.conns[i].id === connId) {
        this.conns[i].send(msg);
        return;
      }
    }
  }

  /**
   * 关闭指定连接并触发断开回调。
   *
   * @param connId 连接标识
   */
  closeConn(connId: string): void {
    this.removeConn(connId);
  }

  /**
   * 关闭服务器与全部成员连接。
   */
  async close(): Promise<void> {
    for (let i: number = 0; i < this.conns.length; i++) {
      this.conns[i].close();
    }
    this.conns = [];
    try {
      await this.server.close();
    } catch (err) {
      const e: BusinessError = err as BusinessError;
      hilog.warn(HH_DOMAIN, HH_TAG, 'tcp server close fail: %{public}s', e.message);
    }
    hilog.info(HH_DOMAIN, HH_TAG, 'tcp host closed');
  }
}

/**
 * 成员端 TCP 客户端：连接房主、收发帧、断线回调。
 */
export class TcpClient {
  private sock: socket.TCPSocket = socket.constructTCPSocketInstance();
  private codec: FrameCodec = new FrameCodec();
  private closed: boolean = false;
  /** 收到房主完整帧回调。 */
  onMessage: (msg: string) => void = (msg: string) => {};
  /** 连接断开回调（close / error 任一触发，保证至多一次）。 */
  onClosed: () => void = () => {};

  /**
   * 连接房主并绑定事件。
   *
   * @param host      房主 IP
   * @param port      房主端口
   * @param timeoutMs 连接超时（ms）
   * @throws BusinessError 连接失败或超时时抛出
   */
  async connect(host: string, port: number, timeoutMs: number): Promise<void> {
    await this.sock.connect({ address: { address: host, port: port }, timeout: timeoutMs });
    this.sock.on('message', (info: socket.SocketMessageInfo): void => {
      const msgs: string[] = this.codec.push(info.message);
      for (let i: number = 0; i < msgs.length; i++) {
        this.onMessage(msgs[i]);
      }
    });
    this.sock.on('close', (): void => {
      this.notifyClosed();
    });
    this.sock.on('error', (err: BusinessError): void => {
      hilog.warn(HH_DOMAIN, HH_TAG, 'tcp client error: %{public}s', err.message);
      this.notifyClosed();
    });
    hilog.info(HH_DOMAIN, HH_TAG, 'tcp client connected to %{public}s:%{public}d', host, port);
  }

  private notifyClosed(): void {
    if (this.closed) {
      return;
    }
    this.closed = true;
    this.onClosed();
  }

  /**
   * 发送一帧文本（已关闭时静默跳过；失败按断开处理）。
   *
   * @param msg JSON 文本
   */
  send(msg: string): void {
    if (this.closed) {
      return;
    }
    this.sock.send({ data: encodeFrame(msg) }).catch((err: BusinessError): void => {
      hilog.warn(HH_DOMAIN, HH_TAG, 'tcp client send fail: %{public}s', err.message);
      this.notifyClosed();
    });
  }

  /** 关闭连接（幂等；先解绑事件避免误报断线）。 */
  close(): void {
    if (this.closed) {
      return;
    }
    this.closed = true;
    this.sock.off('message');
    this.sock.off('close');
    this.sock.off('error');
    this.sock.close().catch((err: BusinessError): void => {
      hilog.warn(HH_DOMAIN, HH_TAG, 'tcp client close fail: %{public}s', err.message);
    });
    hilog.info(HH_DOMAIN, HH_TAG, 'tcp client closed');
  }
}
