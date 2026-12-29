import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo as fs, fileShare } from '@kit.CoreFileKit';
import { http, socket } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import kimihost from 'libkimihost.so';
import { logRecentCrashes } from './Diagnostics';
import { Log, redactSecrets, SafeLogLines } from './Log';
import { KIMI_BIN_DIR, KIMI_CODE_VERSION, KIMI_RESFILE_DIR, NODE_VERSION } from './RuntimeInfo';
import { RuntimeUpdates } from './RuntimeUpdates';

export enum ServerPhase {
  IDLE = 'idle',
  STARTING = 'starting',
  READY = 'ready',
  STOPPING = 'stopping',
  FAILED = 'failed'
}

export class ServerStatus {
  phase: ServerPhase = ServerPhase.IDLE;
  /** 就绪后 Web UI 的完整地址（含 #token=） */
  url: string = '';
  port: number = 0;
  pid: number = 0;
  message: string = '';
  /** 工作目录授权等需要用户处理的提示，为空表示正常 */
  warning: string = '';
}

export type StatusListener = (status: ServerStatus) => void;

class ExitInfo {
  code: number = 0;
  signal: number = 0;
}

// SIGILL、SIGTRAP、SIGABRT、SIGBUS、SIGSEGV：V8 申请可执行内存失败时的典型死法
const JIT_CRASH_SIGNALS: number[] = [4, 5, 6, 7, 11];
const LOG_FORWARD_INTERVAL_MS: number = 1000;
const LOG_FORWARD_MAX_BYTES: number = 64 * 1024;

const PREFERRED_PORT: number = 58637; // 避开终端里 `kimi web` 的默认端口 58627
const PORT_ATTEMPTS: number = 20;
const READY_TIMEOUT_MS: number = 90000;
const READY_POLL_MS: number = 400;
const STOP_GRACE_MS: number = 4000;
const LOG_ROTATE_BYTES: number = 4 * 1024 * 1024;
const SIGTERM: number = 15;
const SIGKILL: number = 9;
const USER_DOCUMENTS: string = '/storage/Users/currentUser/Documents';

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(resolve, ms);
  });
}

function pathExists(path: string): boolean {
  try {
    return fs.accessSync(path);
  } catch (err) {
    return false;
  }
}

function isDirectory(path: string): boolean {
  try {
    return fs.statSync(path).isDirectory();
  } catch (err) {
    return false;
  }
}

function ensureDir(path: string): void {
  try {
    if (!pathExists(path)) {
      fs.mkdirSync(path, true);
    }
  } catch (err) {
    const e = err as BusinessError;
    Log.error(`mkdir ${path} failed (${e.code}): ${e.message}`);
  }
}

function readText(path: string): string {
  return fs.readTextSync(path).trim();
}

function writeText(path: string, text: string, append: boolean): void {
  const mode = fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | (append ? fs.OpenMode.APPEND : fs.OpenMode.TRUNC);
  const file = fs.openSync(path, mode);
  try {
    fs.writeSync(file.fd, text);
  } finally {
    fs.closeSync(file);
  }
}

/** GET 请求，返回 HTTP 状态码；连接失败返回 -1 */
async function httpStatus(url: string, timeoutMs: number): Promise<number> {
  const request = http.createHttp();
  try {
    const response = await request.request(url, {
      method: http.RequestMethod.GET,
      connectTimeout: timeoutMs,
      readTimeout: timeoutMs
    });
    return response.responseCode as number;
  } catch (err) {
    return -1;
  } finally {
    request.destroy();
  }
}

/**
 * 管理内置的 `kimi web` 子进程：选端口、拼环境变量、fork+execve（libkimihost.so）、
 * 轮询 /api/v1/healthz 就绪、读取 server.token 拼出 Web UI 地址，以及停止/重启。
 */
export class KimiServer {
  private static instance: KimiServer | null = null;

  private context: common.UIAbilityContext | null = null;
  private status: ServerStatus = new ServerStatus();
  private listeners: StatusListener[] = [];
  private startSeq: number = 0;
  private operationQueue: Promise<void> = Promise.resolve();
  private disposed: boolean = false;
  private workspaceWarning: string = '';
  private runtimeWarning: string = '';
  private processGroupPid: number = 0;
  private runtimeUpdates: RuntimeUpdates = new RuntimeUpdates();

  homeDir: string = '';
  logPath: string = '';
  private pidPath: string = '';
  private pgidPath: string = '';
  private lastExit: ExitInfo | null = null;
  /** 应用数据目录下存在 debug.flag 时，打开 kimi debug 日志与预加载脚本的调用追踪（很吵，仅排障用） */
  private debug: boolean = false;
  private debugFlagPath: string = '';
  private forwardOffset: number = 0;
  private forwardInode: string = '';
  private forwardLines: SafeLogLines = new SafeLogLines();
  private forwardTimer: number = -1;
  /** 解压后的原生库目录：libc++_shared.so、libkimicompat.so 和 Python 扩展 */
  private libDir: string = '';
  /** 只读随包资源；更新只替换其中的 Kimi JavaScript 包路径 */
  private kimiRoot: string = '';
  private packageRoot: string = '';
  private activeKimiVersion: string = KIMI_CODE_VERSION;
  private workspacePathConfig: string = '';
  private workspaceUriConfig: string = '';
  private customWorkspace: string = '';

  static get(): KimiServer {
    if (KimiServer.instance === null) {
      KimiServer.instance = new KimiServer();
    }
    return KimiServer.instance;
  }

  init(context: common.UIAbilityContext): void {
    this.disposed = false;
    this.startSeq++;
    this.context = context;
    this.homeDir = `${context.filesDir}/home`;
    const logDir = `${context.filesDir}/logs`;
    ensureDir(this.homeDir);
    ensureDir(logDir);
    ensureDir(`${context.filesDir}/workspace`);
    this.logPath = `${logDir}/kimi-server.log`;
    this.pidPath = `${logDir}/kimi-server.pid`;
    this.pgidPath = `${context.filesDir}/kimi-shell.pgids`;
    this.debugFlagPath = `${context.filesDir}/debug.flag`;
    this.workspacePathConfig = `${context.filesDir}/workspace.path`;
    this.workspaceUriConfig = `${context.filesDir}/workspace.uri`;
    try {
      const saved = readText(this.workspacePathConfig);
      if (saved.startsWith('/')) {
        this.customWorkspace = saved;
      }
    } catch (err) {
      this.customWorkspace = '';
    }
    this.libDir = kimihost.nativeLibDir();
    this.kimiRoot = `${context.resourceDir}/${KIMI_RESFILE_DIR}`;
    this.runtimeUpdates.init(context);
    this.selectRuntime();
    Log.info(`native lib dir: ${this.libDir}, kimi root: ${this.kimiRoot}`);
    this.startLogForwarding();
  }

  getStatus(): ServerStatus {
    return this.status;
  }

  get updates(): RuntimeUpdates {
    return this.runtimeUpdates;
  }

  currentKimiVersion(): string {
    return this.activeKimiVersion;
  }

  private selectRuntime(): void {
    const active = this.runtimeUpdates.activeRuntime();
    this.activeKimiVersion = active.version;
    this.packageRoot = active.updated ? active.packageRoot : `${this.kimiRoot}/package`;
  }

  isDebugEnabled(): boolean {
    return pathExists(this.debugFlagPath);
  }

  /** 开关调试日志（files/debug.flag），下次启动服务时生效 */
  setDebugEnabled(enabled: boolean): void {
    try {
      if (enabled) {
        writeText(this.debugFlagPath, '1', false);
      } else if (pathExists(this.debugFlagPath)) {
        fs.unlinkSync(this.debugFlagPath);
      }
    } catch (err) {
      Log.warn(`toggle debug failed: ${String(err)}`);
    }
  }

  subscribe(listener: StatusListener): () => void {
    this.listeners.push(listener);
    listener(this.status);
    return () => {
      this.listeners = this.listeners.filter((item: StatusListener) => item !== listener);
    };
  }

  private update(phase: ServerPhase, message: string): void {
    const next = new ServerStatus();
    next.phase = phase;
    next.message = message;
    next.port = this.status.port;
    next.pid = this.status.pid;
    next.url = phase === ServerPhase.READY ? this.status.url : '';
    const warnings: string[] = [];
    if (this.workspaceWarning !== '') {
      warnings.push(this.workspaceWarning);
    }
    if (this.runtimeWarning !== '') {
      warnings.push(this.runtimeWarning);
    }
    next.warning = phase === ServerPhase.READY ? warnings.join('\n') : '';
    this.status = next;
    Log.info(`server ${phase}: ${message}`);
    for (const listener of this.listeners) {
      listener(next);
    }
  }

  get nodePath(): string {
    return `${KIMI_BIN_DIR}/node.bin`;
  }

  /** 默认工作目录：优先用户选择，其次“文档”，最后回退到应用沙箱 */
  defaultWorkspace(): string {
    if (this.customWorkspace !== '' && isDirectory(this.customWorkspace)) {
      return this.customWorkspace;
    }
    if (pathExists(USER_DOCUMENTS)) {
      return USER_DOCUMENTS;
    }
    return `${this.context?.filesDir}/workspace`;
  }

  async setWorkspace(path: string, uri: string): Promise<void> {
    if (!isDirectory(path)) {
      throw new Error(`工作目录不可用：${path}`);
    }
    const changed = this.customWorkspace !== path;
    writeText(this.workspaceUriConfig, uri, false);
    writeText(this.workspacePathConfig, path, false);
    this.customWorkspace = path;
    if (changed) {
      await this.restart();
    }
  }

  async resetWorkspace(): Promise<void> {
    const changed = this.customWorkspace !== '';
    this.customWorkspace = '';
    try {
      fs.unlinkSync(this.workspacePathConfig);
    } catch (err) {
      // 配置不存在即可
    }
    try {
      fs.unlinkSync(this.workspaceUriConfig);
    } catch (err) {
      // 配置不存在即可
    }
    if (changed) {
      await this.restart();
    }
  }

  /** 新请求立即使在途启动失效，实际进程操作严格串行；关闭 Ability 后不再执行排队操作。 */
  private enqueue(operation: (seq: number) => Promise<void>): Promise<void> {
    const seq = ++this.startSeq;
    const task = this.operationQueue.then(async () => {
      if (this.disposed || seq !== this.startSeq) {
        return;
      }
      await operation(seq);
    });
    this.operationQueue = task.catch((err: Error) => {
      Log.error(`server operation failed: ${err.message}`);
    });
    return task;
  }

  start(): Promise<void> {
    if (this.status.phase === ServerPhase.READY || this.status.phase === ServerPhase.STARTING) {
      return this.operationQueue;
    }
    return this.enqueue((seq: number) => this.startInternal(seq));
  }

  private async restoreWorkspacePermission(): Promise<void> {
    this.workspaceWarning = '';
    if (this.customWorkspace === '') {
      return;
    }
    try {
      const uri = readText(this.workspaceUriConfig);
      if (uri !== '') {
        await fileShare.activatePermission([{
          uri: uri,
          operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE
        }]);
      }
    } catch (err) {
      Log.warn(`restore workspace permission failed: ${String(err)}`);
    }
    if (!isDirectory(this.customWorkspace)) {
      this.workspaceWarning = '上次选择的目录目前无法访问，已切换到默认目录。请重新选择并授权工作目录。';
      this.customWorkspace = '';
    }
  }

  private async startInternal(seq: number): Promise<void> {
    if (this.context === null) {
      throw new Error('KimiServer.init() not called');
    }
    if (this.status.phase === ServerPhase.STARTING || this.status.phase === ServerPhase.READY) {
      return;
    }
    this.update(ServerPhase.STARTING, '正在检查运行时…');
    this.runtimeWarning = '';
    try {
      // PID 会被系统复用；磁盘上的旧 PID 不能作为杀进程的依据。
      this.removePidFile();
      this.rotateLog();
      this.debug = pathExists(this.debugFlagPath);
      await this.restoreWorkspacePermission();
      let rolledBack = false;
      while (seq === this.startSeq && !this.disposed) {
        this.selectRuntime();
        const selected = this.runtimeUpdates.activeRuntime();
        try {
          this.assertRuntimeInstalled();
          await this.launchWithJitCheck(seq);
          return;
        } catch (err) {
          if (seq !== this.startSeq) {
            return;
          }
          if (rolledBack || !selected.updated || !selected.pending) {
            throw err as Error;
          }
          rolledBack = true;
          const failedVersion = selected.version;
          const reason = err instanceof Error ? err.message : String(err);
          Log.error(`updated runtime ${failedVersion} failed its first start: ${reason}`);
          await this.stopProcessGracefully();
          await this.runtimeUpdates.rollback();
          this.runtimeWarning = `Kimi Code ${failedVersion} 首次启动失败，已恢复之前的可用版本。`;
          this.update(ServerPhase.STARTING, this.runtimeWarning);
        }
      }
    } catch (err) {
      if (seq !== this.startSeq) {
        return;
      }
      const message = err instanceof Error ? err.message : String(err);
      await this.stopProcessGracefully();
      if (seq !== this.startSeq || this.disposed) {
        return;
      }
      this.update(ServerPhase.FAILED, message);
      // 崩溃记录由 faultloggerd 异步生成，稍等再查
      const since = Date.now() - 60000;
      setTimeout(() => {
        logRecentCrashes(since);
      }, 5000);
    }
  }

  private async launchWithJitCheck(seq: number): Promise<void> {
    try {
      await this.launch(seq);
    } catch (err) {
      if (seq !== this.startSeq || !this.exitLooksLikeJitFailure()) {
        throw err as Error;
      }
      throw new Error(`${String(err)}\n请检查重签 Profile 是否包含 ` +
        'ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY。缺少该权限时请重新签名安装；' +
        '若权限已具备，请查看崩溃日志。');
    }
  }

  /** 选端口 → 拉起进程 → 等待就绪；未就绪时抛错，被新的 start/stop 取消时直接返回 */
  private async launch(seq: number): Promise<void> {
    const port = await this.pickPort();
    if (seq !== this.startSeq) {
      return;
    }
    this.status.port = port;
    this.update(ServerPhase.STARTING, `正在启动 Kimi Code ${this.activeKimiVersion}（127.0.0.1:${port}）…`);
    this.lastExit = null;
    const pid = this.spawnServer(port, seq);
    this.status.pid = pid;
    this.processGroupPid = pid;
    writeText(this.pidPath, String(pid), false);
    await this.waitReady(port, pid, seq);
    if (seq !== this.startSeq) {
      return;
    }
    if (this.status.pid !== pid || !kimihost.isAlive(pid)) {
      throw new Error(`Kimi Code 服务启动失败（${this.describeLastExit()}），详见日志。`);
    }
    // 在提交候选版本前确认 ArkWeb 所需的服务令牌可读，防止只通过 healthz 就永久切换。
    const token = readText(`${this.homeDir}/.kimi-code/server.token`);
    if (token === '' || /[\s&#]/.test(token)) {
      throw new Error('Kimi Code 本地服务令牌无效，无法打开网页。');
    }
    const active = this.runtimeUpdates.activeRuntime();
    if (active.updated && active.pending && active.version === this.activeKimiVersion) {
      await this.runtimeUpdates.commit();
    }
    if (seq !== this.startSeq || this.disposed) {
      return;
    }
    if (this.status.pid !== pid || !kimihost.isAlive(pid)) {
      throw new Error(`Kimi Code 服务启动失败（${this.describeLastExit()}），详见日志。`);
    }
    this.status.url = `http://127.0.0.1:${port}/#token=${token}`;
    this.update(ServerPhase.READY, `已就绪（Kimi Code ${this.activeKimiVersion}，pid ${pid}）`);
  }

  private exitLooksLikeJitFailure(): boolean {
    const exit = this.lastExit;
    if (exit === null) {
      return false;
    }
    return JIT_CRASH_SIGNALS.indexOf(exit.signal) >= 0 || JIT_CRASH_SIGNALS.indexOf(exit.code - 128) >= 0;
  }

  private describeLastExit(): string {
    const exit = this.lastExit;
    if (exit === null) {
      return '原因未知';
    }
    return exit.signal > 0 ? `被信号 ${exit.signal} 结束` : `退出码 ${exit.code}`;
  }

  /**
   * 沙箱内的日志文件用 hdc 读不到，所以把 node 的输出同步转发到 hilog（tag KimiShell，前缀 [node]），
   * 便于 `hdc shell hilog -x -T KimiShell` 远程排障。token 会被打码。
   */
  private startLogForwarding(): void {
    this.forwardLines.reset(true);
    try {
      if (pathExists(this.logPath)) {
        const stat = fs.statSync(this.logPath);
        this.forwardOffset = stat.size;
        this.forwardInode = String(stat.ino);
      } else {
        this.forwardOffset = 0;
        this.forwardInode = '';
      }
    } catch (err) {
      this.forwardOffset = 0;
    }
    if (this.forwardTimer < 0) {
      this.forwardTimer = setInterval(() => {
        this.forwardLog();
      }, this.isDebugEnabled() ? 50 : LOG_FORWARD_INTERVAL_MS);
    }
  }

  private forwardLog(): void {
    try {
      if (!pathExists(this.logPath)) {
        return;
      }
      const stat = fs.statSync(this.logPath);
      const size = stat.size;
      const inode = String(stat.ino);
      if (inode !== this.forwardInode || size < this.forwardOffset) {
        this.forwardOffset = 0; // 日志被轮转
        this.forwardInode = inode;
        // 原生轮转可能发生在一行中间，首个片段不能单独脱敏后输出。
        this.forwardLines.reset(true);
      }
      if (size === this.forwardOffset) {
        return;
      }
      const length = Math.min(size - this.forwardOffset, LOG_FORWARD_MAX_BYTES);
      const file = fs.openSync(this.logPath, fs.OpenMode.READ_ONLY);
      const buffer = new ArrayBuffer(length);
      let bytesRead = 0;
      try {
        bytesRead = fs.readSync(file.fd, buffer, { offset: this.forwardOffset, length: length });
      } finally {
        fs.closeSync(file);
      }
      this.forwardOffset += bytesRead;
      const decoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
      const text = decoder.decodeToString(new Uint8Array(buffer, 0, bytesRead), { stream: false });
      for (const line of this.forwardLines.push(text)) {
        Log.info(`[node] ${line}`);
      }
    } catch (err) {
      // 转发只是辅助手段，失败不影响服务
    }
  }

  restart(): Promise<void> {
    return this.enqueue(async (seq: number) => {
      await this.stopInternal();
      if (seq === this.startSeq && !this.disposed) {
        await this.startInternal(seq);
      }
    });
  }

  stop(): Promise<void> {
    return this.enqueue(() => this.stopInternal());
  }

  private async stopInternal(): Promise<void> {
    if (this.processGroupPid <= 0) {
      this.update(ServerPhase.IDLE, '已停止');
      return;
    }
    this.update(ServerPhase.STOPPING, '正在停止服务…');
    await this.stopProcessGracefully();
    this.update(ServerPhase.IDLE, '已停止');
  }

  /** Ability 销毁后取消所有排队任务；原生层负责限时回收整个进程组。 */
  stopNow(): void {
    this.disposed = true;
    this.startSeq++;
    this.runtimeUpdates.stopNow();
    this.stopProcess();
    this.update(ServerPhase.IDLE, '已停止');
    if (this.forwardTimer >= 0) {
      clearInterval(this.forwardTimer);
      this.forwardTimer = -1;
    }
  }

  private stopProcess(): void {
    const pid = this.processGroupPid;
    if (pid > 0) {
      kimihost.terminate(pid, STOP_GRACE_MS);
    }
    this.status.pid = 0;
    this.processGroupPid = 0;
    this.removePidFile();
  }

  private async stopProcessGracefully(): Promise<void> {
    const pid = this.processGroupPid;
    if (pid <= 0) {
      return;
    }
    kimihost.kill(pid, SIGTERM);
    const deadline = Date.now() + STOP_GRACE_MS;
    while (kimihost.isGroupAlive(pid) && Date.now() < deadline) {
      await sleep(150);
    }
    if (kimihost.isGroupAlive(pid)) {
      Log.warn(`pid ${pid} did not exit after SIGTERM, sending SIGKILL`);
      kimihost.kill(pid, SIGKILL);
    }
    if (this.status.pid === pid) {
      this.status.pid = 0;
      this.removePidFile();
    }
    if (this.processGroupPid === pid) {
      this.processGroupPid = 0;
    }
    this.cleanupShellGroups();
  }

  private cleanupShellGroups(): void {
    if (!pathExists(this.pgidPath)) {
      return;
    }
    for (const line of readText(this.pgidPath).split('\n')) {
      if (line !== '') {
        kimihost.kill(Number(line), SIGKILL);
      }
    }
    writeText(this.pgidPath, '', false);
  }

  private removePidFile(): void {
    try {
      fs.unlinkSync(this.pidPath);
    } catch (err) {
      // 不存在即可
    }
  }

  private rotateLog(): void {
    try {
      if (pathExists(this.logPath) && fs.statSync(this.logPath).size > LOG_ROTATE_BYTES) {
        fs.renameSync(this.logPath, `${this.logPath}.1`);
      }
    } catch (err) {
      Log.warn(`rotate log failed: ${String(err)}`);
    }
  }

  private assertRuntimeInstalled(): void {
    const required: string[] = [
      this.nodePath,
      `${this.libDir}/libkimicompat.so`,
      `${this.kimiRoot}/package/dist/main.mjs`,
      `${this.kimiRoot}/package/web-dist/index.html`,
      `${this.packageRoot}/dist/main.mjs`,
      `${this.kimiRoot}/runtime/ohos-preload.cjs`,
      `${this.kimiRoot}/runtime/runtime-updater.cjs`,
      `${this.kimiRoot}/npm.tar.gz`,
      `${this.kimiRoot}/npm-extract/node_modules/tar/dist/commonjs/index.min.js`,
      `${this.kimiRoot}/bin/node`,
      `${this.kimiRoot}/bin/python3`,
      `${this.kimiRoot}/bin/git`,
      `${this.kimiRoot}/bin/rg`,
      `${this.kimiRoot}/runtime/process-worker.cjs`,
      `${this.kimiRoot}/runtime/worker-child.cjs`,
      `${KIMI_BIN_DIR}/python3.bin`,
      `${KIMI_BIN_DIR}/git.bin`,
      `${KIMI_BIN_DIR}/rg.bin`
    ];
    // 与 runtime-updater.cjs 的安装校验保持一致。旧布局才使用独立搜索入口。
    if (pathExists(`${this.packageRoot}/web-dist`)) {
      required.push(`${this.packageRoot}/web-dist/index.html`, `${this.packageRoot}/web-dist/boot.js`);
    } else {
      required.push(`${this.packageRoot}/dist-web/index.html`, `${this.packageRoot}/dist/search-worker.mjs`);
    }
    for (const path of required) {
      if (!pathExists(path)) {
        throw new Error(`内置运行时缺失：${path}\n请确认安装包完整，并尝试覆盖安装。`);
      }
    }
  }

  private async pickPort(): Promise<number> {
    for (let i = 0; i < PORT_ATTEMPTS; i++) {
      const port = PREFERRED_PORT + i;
      const probe = socket.constructTCPSocketInstance();
      const address: socket.NetAddress = { address: '127.0.0.1', port: port, family: 1 };
      const options: socket.TCPConnectOptions = { address: address, timeout: 600 };
      try {
        await probe.connect(options);
      } catch (err) {
        return port;
      } finally {
        await probe.close().catch(() => {});
      }
      Log.warn(`port ${port} is in use (TCP)`);
    }
    throw new Error(`端口 ${PREFERRED_PORT}-${PREFERRED_PORT + PORT_ATTEMPTS - 1} 都被占用`);
  }

  private buildEnv(): string[] {
    const ctx = this.context as common.UIAbilityContext;
    // 只读安装目录中的命令启动脚本执行已签名 .bin；可写沙箱中的脚本不可执行。
    const commandDir = `${this.kimiRoot}/bin`;
    const path = [
      commandDir,
      '/data/app/bin',
      '/data/service/hnp/bin',
      '/system/bin',
      '/bin'
    ].join(':');
    return [
      `HOME=${this.homeDir}`,
      `TMPDIR=${ctx.tempDir}`,
      `XDG_CACHE_HOME=${ctx.cacheDir}`,
      `PATH=${path}`,
      `GIT_EXEC_PATH=${commandDir}`,
      `KIMI_HMOS_NATIVE_DIR=${KIMI_BIN_DIR}`,
      `KIMI_HMOS_PGID_FILE=${this.pgidPath}`,
      `GIT_TEMPLATE_DIR=${this.kimiRoot}/git/share/git-core/templates`,
      `PYTHONHOME=${this.kimiRoot}/python`,
      `PYTHONPATH=${this.libDir}:${this.kimiRoot}/python/lib/python3.14:${this.kimiRoot}/python/lib/python3.14/site-packages`,
      `PYTHONPYCACHEPREFIX=${ctx.cacheDir}/python-pycache`,
      `TERMINFO=${this.kimiRoot}/python/share/terminfo`,
      // 私有 HNP 中的 Node、Python 等程序依赖 HAP 解压的共享库
      `LD_LIBRARY_PATH=${this.libDir}`,
      `LD_PRELOAD=${this.libDir}/libkimicompat.so`,
      // libuv 会探测 io_uring_setup，应用沙箱的 seccomp 会拦截
      'UV_USE_IO_URING=0',
      'LANG=zh_CN.UTF-8',
      'TERM=xterm-256color',
      'NO_COLOR=1',
      'NODE_ENV=production',
      'KIMI_HMOS_SHELL=1',
      // 由外壳管理官方 npm 包，禁止 CLI 在只读安装目录另行发起原生自更新。
      'KIMI_CODE_NO_AUTO_UPDATE=1',
      `KIMI_HMOS_DEBUG=${this.debug ? '1' : '0'}`,
      'KIMI_HMOS_SEARCH_WORKER_MODE=process'
    ];
  }

  private spawnServer(port: number, seq: number): number {
    this.cleanupShellGroups();
    // 更换 inode，避免旧退出线程清理到新服务登记的进程组。
    if (pathExists(this.pgidPath)) {
      fs.unlinkSync(this.pgidPath);
    }
    writeText(this.pgidPath, '', false);
    const main = `${this.packageRoot}/dist/main.mjs`;
    const workspace = this.defaultWorkspace();
    Log.info(`workspace: ${workspace}, kimi-code: ${this.activeKimiVersion}`);
    const args: string[] = [this.nodePath];
    args.push(
      '--require', `${this.kimiRoot}/runtime/ohos-preload.cjs`,
      main,
      'web',
      '--no-open',
      '--port', String(port),
      '--web-title', 'Kimi Code'
    );
    if (this.debug) {
      args.push('--log-level', 'debug');
    }
    const header = `\n===== ${new Date().toISOString()} start kimi-code ${this.activeKimiVersion} on node ${NODE_VERSION}` +
      ` port ${port}\n`;
    writeText(this.logPath, header, true);
    return kimihost.spawn({
      file: this.nodePath,
      args: args,
      env: this.buildEnv(),
      cwd: workspace,
      logPath: this.logPath,
      onExit: (pid: number, code: number, signal: number) => {
        this.onChildExit(pid, code, signal, seq);
      }
    });
  }

  private onChildExit(pid: number, code: number, signal: number, seq: number): void {
    if (pid !== this.status.pid) {
      return;
    }
    const exit = new ExitInfo();
    exit.code = code;
    exit.signal = signal;
    this.lastExit = exit;
    this.status.pid = 0;
    this.removePidFile();
    // 独立进程组由原生退出线程回收；这里不再清理，旧服务的回调可能晚于新服务启动。
    // 启动阶段的退出由 waitReady/start 处理。
    if (seq !== this.startSeq || this.status.phase !== ServerPhase.READY) {
      return;
    }
    this.stopProcess();
    this.update(ServerPhase.FAILED, `Kimi Code 服务意外退出（${this.describeLastExit()}），详见日志。`);
  }

  private async waitReady(port: number, pid: number, seq: number): Promise<void> {
    const deadline = Date.now() + READY_TIMEOUT_MS;
    const origin = `http://127.0.0.1:${port}`;
    const healthz = `${origin}/api/v1/healthz`;
    const tokenPath = `${this.homeDir}/.kimi-code/server.token`;
    while (Date.now() < deadline) {
      if (seq !== this.startSeq) {
        return;
      }
      if (this.status.pid !== pid) {
        throw new Error(`Kimi Code 服务启动失败（${this.describeLastExit()}），详见日志。`);
      }
      if ((await httpStatus(healthz, 1500)) === 200 && pathExists(tokenPath)) {
        const web = await httpStatus(`${origin}/`, 3000);
        if (web === 200) {
          return;
        }
        if (web >= 400) {
          throw new Error(`Kimi Code 服务已启动，但网页入口不可用（HTTP ${web}）。`);
        }
      }
      await sleep(READY_POLL_MS);
    }
    throw new Error(`等待服务就绪超时（${READY_TIMEOUT_MS / 1000}s），详见日志。`);
  }

  /** 读取日志尾部，用于启动页/错误页展示；与 hilog 转发一样隐藏 token */
  readLogTail(maxBytes: number): string {
    try {
      if (!pathExists(this.logPath)) {
        return '';
      }
      const size = fs.statSync(this.logPath).size;
      const length = Math.min(size, maxBytes);
      const file = fs.openSync(this.logPath, fs.OpenMode.READ_ONLY);
      try {
        const buffer = new ArrayBuffer(length);
        const bytesRead = fs.readSync(file.fd, buffer, { offset: size - length, length: length });
        const decoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
        let text = decoder.decodeToString(new Uint8Array(buffer, 0, bytesRead), { stream: false });
        // 即使读取了整个文件，轮转后的第一行也可能只是上一文件的后半段。
        const newline = text.indexOf('\n');
        text = newline >= 0 ? text.substring(newline + 1) : '';
        return redactSecrets(text);
      } finally {
        fs.closeSync(file);
      }
    } catch (err) {
      const e = err as BusinessError;
      return `读取日志失败：${e.message}`;
    }
  }
}
