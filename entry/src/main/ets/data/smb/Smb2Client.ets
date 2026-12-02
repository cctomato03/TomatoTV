import { socket } from '@kit.NetworkKit';
import { FileEntry, FileEntryFactory } from '../../model/FileEntry';
import { FileSource } from '../../model/FileSource';
import { FsError, FsErrorKind } from '../fs/FileSystemClient';
import { Ntlm, NtlmCredentials, NtlmMicParams, NtlmV2Result } from './Ntlm';
import { SmbCrypto } from './SmbCrypto';
import { Smb2Codec, Smb2Command, Smb2FileId, Smb2FileInfo, Smb2Header, Smb2Status } from './Smb2Codec';
import { Logger } from '../../utils/Logger';

class PendingResponse {
  private resolveFn: (value: Smb2Header) => void;
  private rejectFn: (reason?: Object) => void;

  constructor(resolve: (value: Smb2Header) => void, reject: (reason?: Object) => void) {
    this.resolveFn = resolve;
    this.rejectFn = reject;
  }

  resolve(header: Smb2Header): void {
    this.resolveFn(header);
  }

  reject(reason: Object): void {
    this.rejectFn(reason);
  }
}

export interface Smb2Options {
  host: string;
  port: number;
  user: string;
  password: string;
  domain: string;
  share: string;
  rootPath: string;
}

// 每次 READ 读取的字节数（SMB2 每 64KB 计 1 个 credit，按长度算 CreditCharge）
const READ_CHUNK: number = 512 * 1024;
// 复用的读句柄上限与空闲回收时间（毫秒）
const READ_HANDLE_LIMIT: number = 6;
const READ_HANDLE_IDLE_MS: number = 60000;

interface ReadHandle {
  fileId: Smb2FileId;
  lastUsed: number;
}
const DIR_OUTPUT_LENGTH: number = 64 * 1024;

/**
 * 纯 ArkTS 的 SMB2 客户端（SMB 2.0.2 / 2.1，NTLMv2，支持报文签名）。
 *
 * 为什么不用原生库：官方 SDK 没有 SMB 能力，自研 NAPI 需要交叉编译 libsmb2 + OpenSSL。
 * 这里直接在 TCPSocket 上实现 SMB2 子集：NEGOTIATE / SESSION_SETUP(NTLMv2) /
 * TREE_CONNECT / CREATE / QUERY_DIRECTORY / QUERY_INFO / READ / CLOSE。
 *
 * 未实现：SMB 3.x 加密与 AES-CMAC 签名、DFS、写操作、compound 请求。
 */
export class Smb2Client {
  private options: Smb2Options;
  private tcp: socket.TCPSocket | null = null;
  private buffer: Uint8Array = new Uint8Array(0);
  private pending: Map<number, PendingResponse> = new Map<number, PendingResponse>();
  // SMB2 要求首个报文的 MessageId 为 0（Windows 服务端会重置 MessageId 非 0 的首包连接）
  private nextMessageId: number = 0;
  private sessionId: number = 0;
  private treeId: number = 0;
  private signingKey: Uint8Array = new Uint8Array(0);
  private requireSigning: boolean = false;
  private closed: boolean = false;
  private dialect: number = 0;
  private readHandles: Map<string, ReadHandle> = new Map<string, ReadHandle>();

  constructor(options: Smb2Options) {
    this.options = options;
  }

  // ---------------- 连接与会话 ----------------
  async connect(): Promise<void> {
    const tcp: socket.TCPSocket = socket.constructTCPSocketInstance();
    this.tcp = tcp;
    tcp.on('message', (info: socket.SocketMessageInfo) => {
      this.onData(new Uint8Array(info.message));
    });
    tcp.on('close', () => {
      this.failAllPending('连接已关闭');
    });
    const address: socket.NetAddress = { address: this.options.host, port: this.options.port, family: 1 };
    const connectOptions: socket.TCPConnectOptions = { address: address, timeout: 15000 };
    try {
      await tcp.connect(connectOptions);
    } catch (err) {
      throw new FsError(FsErrorKind.NETWORK, `无法连接 ${this.options.host}:${this.options.port}`);
    }
    await this.negotiate();
    await this.authenticate();
    await this.treeConnect();
  }

  private async negotiate(): Promise<void> {
    const guid: Uint8Array = new Uint8Array(16);
    for (let i = 0; i < 16; i++) {
      guid[i] = Math.floor(Math.random() * 256);
    }
    const response: Smb2Header = await this.request(Smb2Codec.buildNegotiate(this.allocMessageId(), guid));
    this.requireSigning = Smb2Codec.serverRequiresSigning(response.raw);
    this.dialect = Smb2Codec.dialectOf(response.raw);
    if (this.dialect !== 0x0202 && this.dialect !== 0x0210) {
      Logger.warn('Smb2Client', `服务器协商到方言 ${this.dialect.toString(16)}，仅完整支持 2.1`);
    }
    Logger.info('Smb2Client', `NEGOTIATE ok, dialect=0x${this.dialect.toString(16)}, signingRequired=${this.requireSigning}`);
  }

  private async authenticate(): Promise<void> {
    const type1: Uint8Array = Ntlm.buildType1();
    let blob: Uint8Array = Ntlm.wrapSpnegoInit(type1);
    const negotiateBlob: Uint8Array = blob;
    let challengeBlob: Uint8Array = new Uint8Array(0);

    // 首个 SESSION_SETUP：header SessionId 必须为 0、PreviousSessionId 必须为 0
    let response: Smb2Header = await this.request(
      Smb2Codec.buildSessionSetup(this.allocMessageId(), 0, blob, 0));
    if (response.status === 0xC000000D) {
      // 少数服务端只接受裸 NTLMSSP（不包 SPNEGO），再试一次
      Logger.warn('Smb2Client', 'SPNEGO 形式被拒，改用裸 NTLMSSP 重试');
      blob = type1;
      response = await this.request(Smb2Codec.buildSessionSetup(this.allocMessageId(), 0, blob, 0));
    }
    if (response.status !== Smb2Status.MORE_PROCESSING_REQUIRED && response.status !== Smb2Status.SUCCESS) {
      throw Smb2Client.mapStatus(response.status, Smb2Command.SESSION_SETUP);
    }
    this.sessionId = response.sessionId;
    const serverBlob: Uint8Array = Smb2Codec.sessionSetupBlob(response.raw);
    if (serverBlob.length === 0) {
      // 服务端直接返回成功且不给挑战：视为匿名/来宾会话已建立（如 IPC$ 匿名访问）
      if (response.status === Smb2Status.SUCCESS) {
        Logger.info('Smb2Client', 'SESSION_SETUP 成功但未返回挑战，按匿名会话继续');
        this.requireSigning = false;
        return;
      }
      throw new FsError(FsErrorKind.AUTH, '服务器未返回 NTLM 挑战（可能拒绝 NTLM 认证）');
    }
    challengeBlob = serverBlob;
    const ntlmChallenge = Ntlm.extractNtlmMessage(serverBlob);
    const challenge = Ntlm.parseType2(ntlmChallenge);

    const clientChallenge: Uint8Array = new Uint8Array(8);
    for (let i = 0; i < 8; i++) {
      clientChallenge[i] = Math.floor(Math.random() * 256);
    }
    const credentials: NtlmCredentials = {
      user: this.options.user,
      domain: this.options.domain,
      password: this.options.password
    };
    const mic: NtlmMicParams = { negotiateBlob: negotiateBlob, challengeBlob: challengeBlob };
    const type3: Uint8Array = Ntlm.buildType3(credentials, challenge.serverChallenge, clientChallenge,
      Ntlm.nowFileTime(), challenge.targetInfo, mic);
    blob = Ntlm.wrapSpnegoResp(type3);

    // 携带 Type3 的第二个请求：header SessionId 用服务端分配的会话 id，PreviousSessionId 仍为 0
    response = await this.request(
      Smb2Codec.buildSessionSetup(this.allocMessageId(), this.sessionId, blob, 0));
    if (response.status !== Smb2Status.SUCCESS) {
      throw Smb2Client.mapStatus(response.status, Smb2Command.SESSION_SETUP);
    }
    if (response.sessionId !== 0) {
      this.sessionId = response.sessionId;
    }
    // 会话密钥：无密钥交换时等于 SessionBaseKey
    const computed: NtlmV2Result = Ntlm.computeV2({
      user: this.options.user,
      domain: this.options.domain,
      password: this.options.password,
      serverChallenge: challenge.serverChallenge,
      clientChallenge: clientChallenge,
      fileTime: 0,
      targetInfo: challenge.targetInfo
    });
    this.signingKey = computed.sessionBaseKey;
    Logger.info('Smb2Client', `SESSION_SETUP ok, sessionId=${this.sessionId}`);
  }

  private async treeConnect(): Promise<void> {
    const unc: string = `\\\\${this.options.host}\\${this.options.share}`;
    const response: Smb2Header = await this.request(
      Smb2Codec.buildTreeConnect(this.allocMessageId(), this.sessionId, unc));
    this.treeId = response.treeId;
    Logger.info('Smb2Client', `TREE_CONNECT ok, treeId=${this.treeId}`);
  }

  // ---------------- 传输与签名 ----------------
  private allocMessageId(): number {
    const id: number = this.nextMessageId;
    this.nextMessageId += 1;
    return id;
  }

  private sign(packet: Uint8Array): Uint8Array {
    // 未要求签名时不签：避免会话密钥推导有差异时被服务端判为签名校验失败
    if (!this.requireSigning || this.signingKey.length === 0) {
      return packet;
    }
    const copy: Uint8Array = new Uint8Array(packet);
    for (let i = 48; i < 64; i++) {
      copy[i] = 0;
    }
    const mac: Uint8Array = SmbCrypto.hmacSha256(this.signingKey, copy);
    copy.set(mac.slice(0, 16), 48);
    Ntlm.writeUint32(copy, 16, Ntlm.readUint32(copy, 16) | 0x00000008);
    return copy;
  }

  private async request(packet: Uint8Array): Promise<Smb2Header> {
    return this.requestWithCharge(packet, 0);
  }

  /** charge > 0 时覆盖报文里的 CreditCharge（READ 按读取长度收费） */
  private async requestWithCharge(packet: Uint8Array, charge: number): Promise<Smb2Header> {
    if (this.tcp === null || this.closed) {
      throw new FsError(FsErrorKind.NETWORK, 'SMB 连接已关闭');
    }
    const header: Smb2Header = Smb2Codec.parseHeader(packet);
    const messageId: number = header.messageId;
    const command: number = header.command;
    // CreditCharge：显式指定优先，否则按报文长度/64KB 计算（至少 1）
    const effectiveCharge: number = charge > 0 ? charge : Math.max(1, Math.ceil(packet.length / 65536));
    Ntlm.writeUint16(packet, 6, effectiveCharge);
    // MessageId 是"序列号"：每发一个报文要前进 CreditCharge 步，
    // 否则服务端会以 smb2_validate_sequence_number 直接断开连接（读大块时 charge > 1）。
    if (effectiveCharge > 1) {
      this.nextMessageId += (effectiveCharge - 1);
    }
    const signed: Uint8Array = this.sign(packet);
    const framed: Uint8Array = Smb2Codec.frame(signed);
    const promise: Promise<Smb2Header> = new Promise<Smb2Header>(
      (resolve: (value: Smb2Header) => void, reject: (reason?: Object) => void) => {
        this.pending.set(messageId, new PendingResponse(resolve, reject));
      });
    // 超时保护：必须 reject 掉等待者，只删除 pending 会让 await promise 永远挂起，
    // 上层（尤其是经本地回环代理转发的 FFmpeg 整片扫描）就再也拿不到结果
    const timeout: number = setTimeout(() => {
      const waiter: PendingResponse | undefined = this.pending.get(messageId);
      if (waiter !== undefined) {
        this.pending.delete(messageId);
        Logger.warn('Smb2Client', `${Smb2Client.commandName(command)} 响应超时`);
        waiter.reject(new FsError(FsErrorKind.NETWORK, 'SMB 响应超时'));
      }
    }, 20000);
    try {
      await this.tcp.send({ data: framed.buffer as ArrayBuffer });
    } catch (err) {
      clearTimeout(timeout);
      this.pending.delete(messageId);
      throw new FsError(FsErrorKind.NETWORK, 'SMB 发送失败');
    }
    let response: Smb2Header;
    try {
      response = await promise;
    } finally {
      clearTimeout(timeout);
    }
    if (response.status !== Smb2Status.SUCCESS && response.status !== Smb2Status.BUFFER_OVERFLOW &&
      response.status !== Smb2Status.NO_MORE_FILES && response.status !== Smb2Status.MORE_PROCESSING_REQUIRED &&
      response.status !== Smb2Status.END_OF_FILE) {
      Logger.warn('Smb2Client', `${Smb2Client.commandName(command)} 返回状态 0x${response.status.toString(16)}`);
      throw Smb2Client.mapStatus(response.status, command);
    }
    return response;
  }

  private onData(chunk: Uint8Array): void {
    this.buffer = SmbCrypto.concat(this.buffer, chunk);
    while (this.buffer.length >= 4) {
      const length: number = (this.buffer[1] << 16) | (this.buffer[2] << 8) | this.buffer[3];
      if (this.buffer.length < 4 + length) {
        return;
      }
      const message: Uint8Array = this.buffer.slice(4, 4 + length);
      this.buffer = this.buffer.slice(4 + length);
      try {
        const header: Smb2Header = Smb2Codec.parseHeader(message);
        const waiter: PendingResponse | undefined = this.pending.get(header.messageId);
        if (waiter !== undefined) {
          this.pending.delete(header.messageId);
          waiter.resolve(header);
        } else {
          Logger.debug('Smb2Client', `收到未匹配的 SMB2 报文 messageId=${header.messageId}`);
        }
      } catch (err) {
        Logger.error('Smb2Client', '解析 SMB2 报文失败', err as Error);
      }
    }
  }

  private failAllPending(reason: string): void {
    const waiters: PendingResponse[] = [];
    this.pending.forEach((waiter: PendingResponse) => {
      waiters.push(waiter);
    });
    this.pending.clear();
    for (const waiter of waiters) {
      waiter.reject(new FsError(FsErrorKind.NETWORK, reason));
    }
  }

  private static commandName(command: number): string {
    switch (command) {
      case Smb2Command.NEGOTIATE:
        return 'NEGOTIATE';
      case Smb2Command.SESSION_SETUP:
        return 'SESSION_SETUP';
      case Smb2Command.LOGOFF:
        return 'LOGOFF';
      case Smb2Command.TREE_CONNECT:
        return 'TREE_CONNECT';
      case Smb2Command.CREATE:
        return 'CREATE';
      case Smb2Command.CLOSE:
        return 'CLOSE';
      case Smb2Command.READ:
        return 'READ';
      case Smb2Command.QUERY_DIRECTORY:
        return 'QUERY_DIRECTORY';
      case Smb2Command.QUERY_INFO:
        return 'QUERY_INFO';
      default:
        return `CMD_${command}`;
    }
  }

  private static mapStatus(status: number, command: number): FsError {
    const code: string = `0x${status.toString(16)}`;
    const where: string = Smb2Client.commandName(command);
    if (status === Smb2Status.LOGON_FAILURE) {
      return new FsError(FsErrorKind.AUTH, `STATUS_LOGON_FAILURE(${code})`);
    }
    if (status === Smb2Status.ACCESS_DENIED) {
      return new FsError(FsErrorKind.PERMISSION, `STATUS_ACCESS_DENIED(${code}) @${where}`);
    }
    if (status === Smb2Status.OBJECT_NAME_NOT_FOUND || status === Smb2Status.OBJECT_PATH_NOT_FOUND) {
      return new FsError(FsErrorKind.NOT_FOUND, `STATUS_OBJECT_NOT_FOUND(${code}) @${where}`);
    }
    if (status === Smb2Status.BAD_NETWORK_NAME) {
      return new FsError(FsErrorKind.UNSUPPORTED, '共享名不存在或不可访问（请检查 share 名称）');
    }
    if (status === 0xC000000D) {
      return new FsError(FsErrorKind.SERVER, `STATUS_INVALID_PARAMETER(${code}) @${where}`);
    }
    if (status === 0xC00000BB) {
      return new FsError(FsErrorKind.UNSUPPORTED, `STATUS_NOT_SUPPORTED(${code}) @${where}`);
    }
    if (status === Smb2Status.FILE_IS_A_DIRECTORY) {
      return new FsError(FsErrorKind.SERVER, `STATUS_FILE_IS_A_DIRECTORY(${code}) @${where}`);
    }
    return new FsError(FsErrorKind.SERVER, `${where} 返回 ${code}`);
  }

  // ---------------- 文件操作 ----------------
  /** 逻辑路径 -> SMB 相对路径（反斜杠分隔，无前导分隔符） */
  private toSmbPath(logicalPath: string): string {
    const trimmedRoot: string = this.options.rootPath.length > 0
      ? this.options.rootPath.replace(/^\/+|\/+$/g, '')
      : '';
    let path: string = logicalPath;
    while (path.startsWith('/')) {
      path = path.substring(1);
    }
    while (path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    const combined: string = trimmedRoot.length === 0
      ? path
      : (path.length === 0 ? trimmedRoot : `${trimmedRoot}/${path}`);
    return combined.split('/').filter((part: string) => part.length > 0).join('\\');
  }

  private async open(logicalPath: string, isDirectory: boolean): Promise<Smb2FileId> {
    const response: Smb2Header = await this.request(
      Smb2Codec.buildCreate(this.allocMessageId(), this.sessionId, this.treeId,
        this.toSmbPath(logicalPath), isDirectory));
    return Smb2Codec.parseCreate(response.raw);
  }

  /** 仅供诊断/测试：把现成的 SMB2 报文发出去并返回响应头（不做状态校验） */
  async sendRaw(packet: Uint8Array): Promise<Smb2Header> {
    return this.request(packet);
  }

  /** 仅供诊断/测试：取一个 messageId（服务端用 credit 窗口校验，必须顺序递增） */
  debugAllocMessageId(): number {
    return this.allocMessageId();
  }

  /** 当前会话/树（诊断用） */
  sessionAndTree(): string {
    return `session=${this.sessionId} tree=${this.treeId} dialect=0x${this.dialect.toString(16)}`;
  }

  /**
   * 取一个"复用"的读句柄：视频/音频边播边读时每 512KB 都要读一次，
   * 若每次 CREATE+CLOSE（3 个往返）会非常慢，这里按路径缓存句柄。
   */
  private async handleForRead(logicalPath: string): Promise<Smb2FileId> {
    this.dropIdleHandles();
    const existing: ReadHandle | undefined = this.readHandles.get(logicalPath);
    if (existing !== undefined) {
      existing.lastUsed = Date.now();
      return existing.fileId;
    }
    const fileId: Smb2FileId = await this.open(logicalPath, false);
    if (this.readHandles.size >= READ_HANDLE_LIMIT) {
      const oldest: string = this.oldestHandlePath();
      if (oldest.length > 0) {
        await this.releaseReadHandle(oldest);
      }
    }
    const handle: ReadHandle = { fileId: fileId, lastUsed: Date.now() };
    this.readHandles.set(logicalPath, handle);
    return fileId;
  }

  private oldestHandlePath(): string {
    let oldestPath: string = '';
    let oldestTime: number = Number.MAX_VALUE;
    this.readHandles.forEach((handle: ReadHandle, path: string) => {
      if (handle.lastUsed < oldestTime) {
        oldestTime = handle.lastUsed;
        oldestPath = path;
      }
    });
    return oldestPath;
  }

  private dropIdleHandles(): void {
    const now: number = Date.now();
    const expired: string[] = [];
    this.readHandles.forEach((handle: ReadHandle, path: string) => {
      if (now - handle.lastUsed > READ_HANDLE_IDLE_MS) {
        expired.push(path);
      }
    });
    for (const path of expired) {
      const handle: ReadHandle | undefined = this.readHandles.get(path);
      this.readHandles.delete(path);
      if (handle !== undefined) {
        this.request(Smb2Codec.buildClose(this.allocMessageId(), this.sessionId, this.treeId, handle.fileId))
          .catch((err: Error) => {
            Logger.debug('Smb2Client', '关闭空闲读句柄失败');
          });
      }
    }
  }

  private async releaseReadHandle(logicalPath: string): Promise<void> {
    const handle: ReadHandle | undefined = this.readHandles.get(logicalPath);
    if (handle === undefined) {
      return;
    }
    this.readHandles.delete(logicalPath);
    await this.closeHandle(handle.fileId);
  }

  /** 释放全部读句柄（来源失效/连接关闭时调用） */
  async releaseReadHandles(): Promise<void> {
    const paths: string[] = [];
    this.readHandles.forEach((handle: ReadHandle, path: string) => {
      paths.push(path);
    });
    for (const path of paths) {
      await this.releaseReadHandle(path);
    }
  }

  private async closeHandle(fileId: Smb2FileId): Promise<void> {
    try {
      await this.request(Smb2Codec.buildClose(this.allocMessageId(), this.sessionId, this.treeId, fileId));
    } catch (err) {
      Logger.warn('Smb2Client', '关闭 SMB 句柄失败');
    }
  }

  async list(logicalPath: string): Promise<FileEntry[]> {
    const fileId: Smb2FileId = await this.open(logicalPath, true);
    const entries: FileEntry[] = [];
    let rounds: number = 0;
    let lastFirstPath: string = '';
    try {
      while (true) {
        rounds++;
        if (rounds > 4096) {
          Logger.warn('Smb2Client', '目录枚举轮次异常，提前结束');
          break;
        }
        let response: Smb2Header;
        try {
          response = await this.request(Smb2Codec.buildQueryDirectory(this.allocMessageId(), this.sessionId,
            this.treeId, fileId, '*', DIR_OUTPUT_LENGTH));
        } catch (err) {
          // 枚举结束时部分服务端直接返回 STATUS_NO_MORE_FILES
          if (err instanceof FsError && err.message.includes('80000006')) {
            break;
          }
          if (err instanceof Error) {
            throw err;
          }
          throw new FsError(FsErrorKind.SERVER, 'QUERY_DIRECTORY failed');
        }
        if (response.status === Smb2Status.NO_MORE_FILES) {
          break;
        }
        const batch: FileEntry[] = Smb2Codec.parseQueryDirectory(response.raw,
          logicalPath.length === 0 ? '/' : logicalPath);
        if (batch.length === 0) {
          break;
        }
        if (rounds > 1 && batch[0].path === lastFirstPath) {
          // 服务端没有推进枚举位置，避免死循环
          Logger.warn('Smb2Client', '服务端未推进目录枚举，提前结束');
          break;
        }
        lastFirstPath = batch[0].path;
        for (const entry of batch) {
          entries.push(entry);
        }
      }
    } finally {
      await this.closeHandle(fileId);
    }
    return entries;
  }

  async stat(logicalPath: string): Promise<FileEntry> {
    const name: string = Smb2Client.baseNameOf(logicalPath);
    let fileId: Smb2FileId;
    let isDirectory: boolean = false;
    try {
      fileId = await this.open(logicalPath, false);
    } catch (err) {
      if (err instanceof FsError && err.kind === FsErrorKind.SERVER) {
        fileId = await this.open(logicalPath, true);
        isDirectory = true;
      } else if (err instanceof Error) {
        throw err;
      } else {
        throw new FsError(FsErrorKind.SERVER, '无法打开文件');
      }
    }
    try {
      const response: Smb2Header = await this.request(
        Smb2Codec.buildQueryInfo(this.allocMessageId(), this.sessionId, this.treeId, fileId, 4096));
      const info: Smb2FileInfo = Smb2Codec.parseQueryInfo(response.raw);
      if (info.isDirectory || isDirectory) {
        return FileEntryFactory.directory(name, logicalPath, info.modified);
      }
      return FileEntryFactory.file(name, logicalPath, info.size, info.modified, '');
    } finally {
      await this.closeHandle(fileId);
    }
  }

  async readRange(logicalPath: string, offset: number, length: number): Promise<ArrayBuffer> {
    const fileId: Smb2FileId = await this.handleForRead(logicalPath);
    const chunks: Uint8Array[] = [];
    let total: number = 0;
    let position: number = offset;
    while (total < length) {
      const want: number = Math.min(READ_CHUNK, length - total);
      // READ 的 CreditCharge 按"要读的字节数"计算（每 64KB 一个 credit）
      const charge: number = Math.max(1, Math.ceil(want / 65536));
      const response: Smb2Header = await this.requestWithCharge(
        Smb2Codec.buildRead(this.allocMessageId(), this.sessionId, this.treeId, fileId, position, want), charge);
      if (response.status !== Smb2Status.SUCCESS) {
        // 例如 STATUS_END_OF_FILE：读到文件末尾了
        break;
      }
      const data: Uint8Array = Smb2Codec.parseReadData(response.raw);
      if (data.length === 0) {
        break;
      }
      chunks.push(data);
      total += data.length;
      position += data.length;
      if (data.length < want) {
        break;
      }
    }
    const merged: Uint8Array = SmbCrypto.concat(...chunks);
    return merged.buffer as ArrayBuffer;
  }

  private static baseNameOf(path: string): string {
    const trimmed: string = path.endsWith('/') ? path.substring(0, path.length - 1) : path;
    const slash: number = trimmed.lastIndexOf('/');
    return slash >= 0 ? trimmed.substring(slash + 1) : trimmed;
  }

  async test(): Promise<void> {
    await this.list('/');
  }

  async close(): Promise<void> {
    if (this.closed) {
      return;
    }
    await this.releaseReadHandles();
    this.closed = true;
    if (this.tcp !== null && this.sessionId !== 0) {
      try {
        const packet: Uint8Array = Smb2Codec.buildHeader(Smb2Command.LOGOFF, this.allocMessageId(), 0,
          this.sessionId, 32, 0);
        const body: Uint8Array = SmbCrypto.concat(Smb2Codec.u16(4), Smb2Codec.u16(0));
        await this.tcp.send({ data: Smb2Codec.frame(SmbCrypto.concat(packet, body)).buffer as ArrayBuffer });
      } catch (err) {
        Logger.debug('Smb2Client', 'LOGOFF 失败');
      }
    }
    if (this.tcp !== null) {
      try {
        await this.tcp.close();
      } catch (err) {
        Logger.debug('Smb2Client', '关闭 socket 失败');
      }
      this.tcp = null;
    }
    this.failAllPending('客户端已关闭');
  }

  static optionsFromSource(source: FileSource, password: string): Smb2Options {
    return {
      host: source.host,
      port: source.port > 0 ? source.port : 445,
      user: source.username,
      password: password,
      domain: source.domain,
      share: source.share,
      rootPath: source.rootPath
    };
  }
}
