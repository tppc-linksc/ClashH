// ClashVpnAbility：系统 VPN 扩展与 mihomo 内核的宿主进程。

import { VpnExtensionAbility, socket } from '@kit.NetworkKit';
import { Want, common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { parseYaml } from '../utils/YamlParser';
import { isOwnVpnActive } from '../service/VpnNetworkStatus';
import { pushVpnGoneToForms } from '../service/CardDisconnectPush';
import { applyDomesticDirectRules } from '../service/DomesticDirectRules';
import {
  AppState,
  SocketProxyService,
  ClashVpnService,
  RpcMethod,
  RpcRequest,
  RpcResult,
  RPC_EOF
} from 'proxy_core';
import {
  initClash,
  startTun,
  stopTun,
  startListener,
  stopListener,
  setFdMap,
  validateConfig,
  updateConfig,
  getTraffic,
  getTotalTraffic,
  resetTraffic,
  getProxies,
  changeProxy,
  asyncTestDelay,
  getConnections,
  closeConnections,
  closeConnection,
  getExternalProviders,
  getVpnOptions,
  getMemory,
  getRequestList,
  clearRequestList,
  updateDns,
  startLog,
  stopLog
} from 'libflclash.so';

const TAG = 'ClashVpnAbility';
const DEFAULT_TEST_URL = 'http://www.gstatic.com/generate_204';

interface ChangeProxyRequest {
  'group-name': string;
  'proxy-name': string;
}

interface DelayRequest {
  'proxy-name': string;
  timeout: number;
  'test-url': string;
}

interface TunnelStateResponse {
  running: boolean;
  /** 内核当前已应用的配置 ID，空串表示尚未加载。UI 用它避免重复 Load。 */
  profileId: string;
  /** 当前已应用的运行参数签名（mode + mixedPort + domesticDirect），变了才需要重载配置。 */
  optionsSig: string;
}

/** 影响配置内容的运行参数签名：只包含 loadProfile 会合并进配置的字段。 */
function optionsSignature(state: OptionState): string {
  return JSON.stringify([state.mode ?? '', state.mixedPort ?? 0, state.domesticDirect !== false]);
}

/** QueryProxyGroup 响应：ClashBox 内核返回裸代理表，这里包装出真实模式。 */
interface ProxiesEnvelope {
  proxies: Record<string, Object>;
  mode: string;
}

interface RuntimeResponse {
  milliseconds: number;
}

interface OptionState {
  mode?: string;
  mixedPort?: number;
  dns?: string;
  /** 规则模式下是否补国内直连规则；undefined 视为开启。 */
  domesticDirect?: boolean;
}

interface ConfigExtendedParams {
  'is-patch': boolean;
  'is-compatible': boolean;
  'selected-map': Record<string, string>;
  'override-dns': boolean;
  'test-url': string;
}

interface UpdateConfigRequest {
  'profile-id': string;
  config: Record<string, Object | undefined>;
  params: ConfigExtendedParams;
}

interface GeoXUrls {
  mmdb: string;
  asn: string;
  geoip: string;
  geosite: string;
}

interface GeoResource {
  fileName: string;
}

/**
 * TUN 默认参数。
 * 内核的 overwriteConfig 会把 tun.stack / tun.dns-hijack 等字段无条件覆盖成这里传过去的值，
 * 不传就会退化成 Go 零值：stack=gVisor、dns-hijack 为空。
 * dns-hijack 为空时内核只兜底劫持 172.19.0.2:53，
 * 应用直连 8.8.8.8 一类硬编码 DNS 的查询不会被接管（X / YouTube 客户端就是这么做的）。
 */
function defaultTunConfig(): Record<string, Object> {
  const tun: Record<string, Object> = {};
  tun['enable'] = true;
  tun['stack'] = 'Mixed';
  tun['dns-hijack'] = ['any:53', 'tcp://any:53'];
  // 路由与网卡由鸿蒙 VpnExtension 管理，内核不要再自己接管。
  tun['auto-route'] = false;
  tun['auto-detect-interface'] = false;
  // 与 ClashVpnService 的 VpnConfig.mtu 保持一致。
  tun['mtu'] = 1400;
  // 与 ClashBox 参考实现保持一致，减少与已验证配置的偏差。
  tun['endpoint-independent-nat'] = false;
  return tun;
}

/** DNS 默认参数。仅在配置自身没有 dns 段时使用。 */
function defaultDnsConfig(): Record<string, Object> {
  const dns: Record<string, Object> = {};
  dns['enable'] = true;
  dns['listen'] = '0.0.0.0:1053';
  dns['ipv6'] = false;
  dns['enhanced-mode'] = 'fake-ip';
  dns['fake-ip-range'] = '198.18.0.1/16';
  dns['fake-ip-filter'] = ['*.lan', '*.local', '+.msftconnecttest.com', '+.msftncsi.com'];
  dns['default-nameserver'] = ['223.5.5.5', '119.29.29.29'];
  dns['nameserver'] = ['https://doh.pub/dns-query', 'https://dns.alidns.com/dns-query'];
  // 节点域名必须用直连 DNS 解析，否则解析请求会绕回隧道自身。
  dns['proxy-server-nameserver'] = ['https://doh.pub/dns-query', '223.5.5.5'];
  return dns;
}

/**
 * 嗅探默认参数。仅在配置自身没有 sniffer 段时使用。
 * 走 fake-ip 时很多流量（尤其 QUIC）只带 IP，不嗅探域名就无法命中域名规则。
 */
function defaultSnifferConfig(): Record<string, Object> {
  // 预编译核心的 RawSniffingConfig.Ports 是 []string；数字会使整份配置加载失败。
  const tcp: Record<string, Object> = {};
  tcp['ports'] = ['443', '80', '8080', '8443'];
  const udp: Record<string, Object> = {};
  udp['ports'] = ['443'];
  const sniff: Record<string, Object> = {};
  sniff['HTTP'] = tcp;
  sniff['TLS'] = tcp;
  sniff['QUIC'] = udp;

  const sniffer: Record<string, Object> = {};
  sniffer['enable'] = true;
  sniffer['parse-pure-ip'] = true;
  sniffer['override-destination'] = false;
  sniffer['sniff'] = sniff;
  sniffer['skip-domain'] = ['Mijia Cloud', '+.push.apple.com'];
  return sniffer;
}

/** 以 base 为底、defaults 补齐缺失键。配置自己写了什么就以配置为准。 */
function withDefaults(base: Object | undefined, defaults: Record<string, Object>): Record<string, Object> {
  const merged: Record<string, Object> = defaults;
  if (base === undefined || base === null) {
    return merged;
  }
  const existing = base as Record<string, Object>;
  const keys = Object.keys(existing);
  for (const key of keys) {
    merged[key] = existing[key];
  }
  return merged;
}

interface ProfileSelectionEntry {
  uid: string;
  proxySelected?: Record<string, string>;
}

interface ProfileSelectionStore {
  profiles: ProfileSelectionEntry[];
}

export default class ClashVpnAbility extends VpnExtensionAbility {
  private proxyService: SocketProxyService | null = null;

  async onCreate(want: Want): Promise<void> {
    console.info(TAG, 'onCreate 启动 VPN 服务');
    try {
      AppState.init(this.context.filesDir);
      const vpnService = new ClashVpnServiceImpl(this.context);
      this.proxyService = new SocketProxyService(this.context, vpnService);
      await this.proxyService.startService();
      console.info(TAG, 'VPN 服务启动成功');
    } catch (error) {
      console.error(TAG, 'VPN 服务启动失败: ' + (error as Error).message);
    }
  }

  async onDestroy(): Promise<void> {
    console.info(TAG, 'onDestroy 停止 VPN 服务');
    // 最先推：扩展销毁后系统随时可能回收本进程，卡片不能停在「已连接」。
    // 不 await，避免拖慢销毁流程；失败也无所谓，还有卡片定时刷新兜底。
    void pushVpnGoneToForms(this.context);
    try {
      if (this.proxyService) {
        await this.proxyService.destroy();
      }
    } catch (error) {
      console.error(TAG, 'VPN 服务销毁失败: ' + (error as Error).message);
    } finally {
      this.proxyService = null;
    }
  }
}

/** 在 VPN 扩展进程内直接分发 RPC 到 Go NAPI，避免重复的第二层 Unix Socket。 */
class ClashVpnServiceImpl extends ClashVpnService {
  private buffers: Map<number, string> = new Map();
  private coreInitialized: boolean = false;
  private running: boolean = false;
  private startedAt: number = 0;
  private optionState: OptionState = {};
  private loadedProfileId: string = '';
  /** 上次 Load 时应用的运行参数签名，用来判断「能不能跳过重载」。 */
  private loadedOptionsSig: string = '';
  /** 内核当前实际生效的代理模式，供 UI 展示，避免把默认值误当成真实值。 */
  private currentMode: string = '';

  constructor(context: common.Context) {
    super(context);
  }

  async init(): Promise<void> {
    if (this.coreInitialized) {
      return;
    }
    await this.ensureGeoResources();
    this.coreInitialized = initClash(this.context.filesDir);
    if (!this.coreInitialized) {
      throw new Error('mihomo 内核初始化失败');
    }
    AppState.setCoreVersion('mihomo · ClashBox core');
    console.info(TAG, 'mihomo 内核初始化成功');
  }

  /**
   * 将随 HAP 打包的 Geo 数据复制到 mihomo homeDir。
   * 按文件大小判断版本，既支持首次离线启动，也避免每次启动重复复制约 42 MB 数据。
   */
  private async ensureGeoResources(): Promise<void> {
    const resources: GeoResource[] = [
      { fileName: 'geoip.metadb' },
      { fileName: 'GeoIP.dat' },
      { fileName: 'GeoSite.dat' },
      { fileName: 'ASN.mmdb' }
    ];
    for (const resource of resources) {
      const sourcePath = `${this.context.resourceDir}/${resource.fileName}`;
      const targetPath = `${this.context.filesDir}/${resource.fileName}`;
      try {
        const sourceStat = await fileIo.stat(sourcePath);
        let needsCopy = true;
        try {
          const targetStat = await fileIo.stat(targetPath);
          needsCopy = targetStat.size !== sourceStat.size;
        } catch (error) {
          needsCopy = true;
        }
        if (needsCopy) {
          await fileIo.copyFile(sourcePath, targetPath);
        }
      } catch (error) {
        throw new Error('初始化 ' + resource.fileName + ' 失败: ' + (error as Error).message);
      }
    }
  }

  async onRemoteMessageRequest(client: socket.LocalSocketConnection,
    message: socket.LocalSocketMessageInfo): Promise<void> {
    const chunk = this.decoder.decodeToString(new Uint8Array(message.message));
    let buffer = (this.buffers.get(client.clientId) ?? '') + chunk;
    let separator = buffer.indexOf(RPC_EOF);
    while (separator >= 0) {
      const raw = buffer.substring(0, separator);
      buffer = buffer.substring(separator + RPC_EOF.length);
      if (raw.length > 0) {
        await this.handleRawRequest(client, raw);
      }
      separator = buffer.indexOf(RPC_EOF);
    }
    this.buffers.set(client.clientId, buffer);
  }

  override async stopVpn(): Promise<void> {
    stopLog();
    if (this.running) {
      stopTun();
      stopListener();
      this.running = false;
      this.startedAt = 0;
      AppState.setCoreRunning(false);
    }
    await super.stopVpn();
  }

  private async handleRawRequest(client: socket.LocalSocketConnection, raw: string): Promise<void> {
    let request: RpcRequest;
    try {
      request = JSON.parse(raw) as RpcRequest;
    } catch (error) {
      await this.sendClient(client, {
        key: 0,
        method: RpcMethod.QueryTunnelState,
        error: 'RPC 请求格式错误: ' + (error as Error).message
      });
      return;
    }

    const result: RpcResult = { key: request.key, method: request.method };
    try {
      result.result = await this.dispatch(client, request);
    } catch (error) {
      result.error = (error as Error).message;
      console.error(TAG, 'RPC ' + RpcMethod[request.method] + ' 失败: ' + result.error);
    }
    await this.sendClient(client, result);
  }

  private async dispatch(client: socket.LocalSocketConnection, request: RpcRequest): Promise<string> {
    // 说明：这里只做分发，性能相关的时间戳在各分支里按需打印。
    switch (request.method) {
      case RpcMethod.QueryTrafficNow:
        return getTraffic();
      case RpcMethod.QueryTunnelState:
        const systemVpnActive = await isOwnVpnActive();
        return JSON.stringify({
          running: this.running && systemVpnActive !== false,
          profileId: this.loadedProfileId,
          optionsSig: this.loadedOptionsSig
        } as TunnelStateResponse);
      case RpcMethod.QueryTrafficTotal:
        return getTotalTraffic();
      case RpcMethod.QueryProxyGroup:
        return this.queryProxyGroups();
      case RpcMethod.QueryProviders:
        return getExternalProviders();
      case RpcMethod.ChangeProxy:
        const changeResult: string = await changeProxy(JSON.stringify({
          'group-name': this.stringParam(request, 0, '代理组'),
          'proxy-name': this.stringParam(request, 1, '代理节点')
        } as ChangeProxyRequest)) as string;
        // ClashBox 内核成功时返回空字符串，失败时返回错误文本。
        // 不转成 RPC 错误的话，UI 会误以为已切换。
        if (changeResult.length > 0) {
          throw new Error(changeResult);
        }
        return '{"status":"ok"}';
      case RpcMethod.HealthCheck:
        return this.testDelay(this.stringParam(request, 0, '代理节点'));
      case RpcMethod.HealthCheckBatch:
        return this.testDelayBatch(request);
      case RpcMethod.QueryConnections:
        return getConnections();
      case RpcMethod.CloseConnection:
        closeConnection(this.stringParam(request, 0, '连接 ID'));
        return '{"status":"ok"}';
      case RpcMethod.ClearConnections:
        closeConnections();
        return '{"status":"ok"}';
      case RpcMethod.Load:
        return this.loadProfile(this.stringParam(request, 0, '配置 ID'));
      case RpcMethod.StartClash:
        return this.startCore();
      case RpcMethod.StopClash:
        await this.stopVpn();
        return '{"status":"ok"}';
      case RpcMethod.ValidConfig:
        return validateConfig(this.stringParam(request, 0, '配置内容'));
      case RpcMethod.Reset:
        resetTraffic();
        return '{"status":"ok"}';
      case RpcMethod.SetLogObserver:
        this.observeLogs(client);
        return '{"status":"ok"}';
      case RpcMethod.StopLogObserver:
        stopLog();
        return '{"status":"ok"}';
      case RpcMethod.VpnOptions:
        return getVpnOptions();
      case RpcMethod.SetOptionState:
        const optionState = this.stringParam(request, 0, 'VPN 设置');
        const options = JSON.parse(optionState) as OptionState;
        this.optionState = {
          mode: options.mode ?? this.optionState.mode,
          mixedPort: options.mixedPort ?? this.optionState.mixedPort,
          dns: options.dns ?? this.optionState.dns,
          domesticDirect: options.domesticDirect ?? this.optionState.domesticDirect
        };
        // 第二个参数为 true 时表示「调用方马上会自己 Load」，
        // 不要在这里顺手重载一次，否则连接流程会连做两次配置解析（实测多花 1.3s）。
        const skipReload = request.params.length > 1 && request.params[1] === true;
        const shouldReload = !skipReload && this.coreInitialized && this.loadedProfileId.length > 0 &&
          (options.mode !== undefined || options.mixedPort !== undefined ||
            options.domesticDirect !== undefined);
        if (shouldReload) {
          await this.loadProfile(this.loadedProfileId);
        } else if (this.coreInitialized && options.dns) {
          await updateDns(options.dns);
        }
        return '{"status":"ok"}';
      case RpcMethod.GetVpnRunTime:
        return JSON.stringify({
          milliseconds: this.running ? Date.now() - this.startedAt : 0
        } as RuntimeResponse);
      case RpcMethod.VpnConfigInited:
      case RpcMethod.RegisterOnMessage:
        return '{"status":"ok"}';
      case RpcMethod.SetSystemDns:
        await updateDns(this.stringParam(request, 0, 'DNS'));
        return '{"status":"ok"}';
      case RpcMethod.GetVersion:
        return '{"version":"mihomo · ClashBox core"}';
      case RpcMethod.GetMemory:
        return await getMemory();
      case RpcMethod.GetRequestList:
        return getRequestList();
      case RpcMethod.ClearRequestList:
        clearRequestList();
        return '{"status":"ok"}';
      default:
        throw new Error('暂不支持的 RPC 方法: ' + request.method);
    }
  }

  /** 包装代理表并附带真实运行模式，兼容仓库源码版 { proxies, mode } 与 ClashBox 裸表两种结构。 */
  private queryProxyGroups(): string {
    const raw: string = getProxies();
    try {
      const parsed = JSON.parse(raw) as Record<string, Object>;
      if (parsed['proxies'] !== undefined) {
        return raw;
      }
      return JSON.stringify({ proxies: parsed, mode: this.currentMode || 'rule' } as ProxiesEnvelope);
    } catch (error) {
      console.warn(TAG, '包装代理列表失败: ' + (error as Error).message);
      return raw;
    }
  }

  private async startCore(): Promise<string> {
    await this.init();
    if (this.running) {
      const systemVpnActive = await isOwnVpnActive();
      if (systemVpnActive !== false) {
        return JSON.stringify({ status: 'ok', running: true });
      }
      console.warn(TAG, '内核仍标记为运行，但系统 VPN 网卡已消失；重建隧道');
      await this.stopVpn();
    }
    const t0 = Date.now();
    const tunFd = await this.getTunFd();
    console.info(TAG, '[timing] start.getTunFd +' + String(Date.now() - t0) + 'ms');
    if (tunFd < 0) {
      throw new Error('无法创建系统 VPN 虚拟网卡');
    }
    try {
      await this.protectProcess();
      startListener();
      startTun(tunFd, (id: number, fd: number) => {
        this.protect(fd).then(() => {
          setFdMap(id);
        }).catch((error: Error) => {
          console.error(TAG, '保护内核出站 socket 失败: id=' + id + ', ' + error.message);
        });
      });
      this.running = true;
      this.startedAt = Date.now();
      AppState.setCoreRunning(true);
      return JSON.stringify({ status: 'ok', running: true });
    } catch (error) {
      await super.stopVpn();
      throw new Error((error as Error).message);
    }
  }

  /** 将仓库中的 YAML 转成 ClashBox 内核接受的 RawConfig，并立即应用。 */
  private async loadProfile(profileId: string): Promise<string> {
    const t0 = Date.now();
    const lap = (label: string): void => {
      console.info(TAG, '[timing] load.' + label + ' +' + String(Date.now() - t0) + 'ms');
    };
    await this.init();
    lap('init');
    const profilePath = `${this.context.filesDir}/profiles/${profileId}.yaml`;
    let yamlContent = '';
    try {
      yamlContent = await fileIo.readText(profilePath);
    } catch (error) {
      throw new Error('读取配置文件失败: ' + (error as Error).message);
    }
    lap('read');
    if (yamlContent.trim().length === 0) {
      throw new Error('配置文件内容为空');
    }

    let rawConfig: Record<string, Object | undefined>;
    try {
      rawConfig = parseYaml(yamlContent);
    } catch (error) {
      throw new Error('YAML 解析失败: ' + (error as Error).message);
    }
    if (!rawConfig || typeof rawConfig !== 'object') {
      throw new Error('配置不是有效的 Clash/Mihomo YAML');
    }
    lap('parseYaml');
    // 参考内核并不导出 setState，运行参数应在加载配置时合并，
    // 避免 VPN 扩展因引用不存在的 NAPI 函数而整个加载失败。
    let appliedMode = typeof rawConfig['mode'] === 'string' ? String(rawConfig['mode']).toLowerCase() : 'rule';
    if (appliedMode !== 'rule' && appliedMode !== 'global' && appliedMode !== 'direct') {
      appliedMode = 'rule';
    }
    if (this.optionState.mode) {
      rawConfig['mode'] = this.optionState.mode;
      appliedMode = this.optionState.mode;
    }
    if (this.optionState.mixedPort && this.optionState.mixedPort >= 1024 && this.optionState.mixedPort <= 65535) {
      rawConfig['mixed-port'] = this.optionState.mixedPort;
    }
    // 订阅通常不携带 geox-url；ClashBox 的配置覆盖逻辑会把默认值覆盖为空，
    // 随后 GEOIP/GEOSITE 规则会尝试从空 URL 下载资源并导致整份配置加载失败。
    if (!rawConfig['geox-url']) {
      const geoXUrls: GeoXUrls = {
        'mmdb': 'https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.metadb',
        'asn': 'https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/GeoLite2-ASN.mmdb',
        'geoip': 'https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.dat',
        'geosite': 'https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geosite.dat'
      };
      rawConfig['geox-url'] = geoXUrls;
    }
    // geodata-loader 未显式指定时必须补默认值：Go 侧 hub.go 对 JSON 直接
    // Unmarshal 到 RawConfig，缺失键会反序列化为空字符串，随后
    // executor.ApplyConfig 里 geodata.SetLoader("") 会覆盖内核默认的
    // memconservative 加载器，导致 GEOSITE 规则报
    // "load GeoSite data error, unable to locate GeoData loader"。
    if (!rawConfig['geodata-loader']) {
      rawConfig['geodata-loader'] = 'memconservative';
    }

    // TUN 字段被内核无条件覆盖，必须每次都完整下发。
    rawConfig['tun'] = withDefaults(rawConfig['tun'], defaultTunConfig());
    // DNS 只有在“开启 + 配了 nameserver”时才算可用。
    // 机场订阅常见 dns.enable: false（本例就是），此时内核退回系统解析器；
    // 鸿蒙 VPN 扩展进程里的系统解析不可靠，而 TUN 又把 53 端口整个劫持给内核，
    // 结果是所有节点域名都解析不出来 —— 表现为整页节点全部超时。
    // 因此这类“关掉的 dns 段”等同于没有，直接换成默认 DNS。
    const hasOwnDns = this.hasUsableDns(rawConfig['dns']);
    if (hasOwnDns) {
      // 自带 DNS 时尊重配置，但仍要保证 proxy-server-nameserver 存在：
      // 节点域名若走代理 DNS，解析请求会绕回隧道自身。
      rawConfig['dns'] = this.ensureProxyServerNameserver(rawConfig['dns']);
    } else {
      rawConfig['dns'] = defaultDnsConfig();
    }
    console.info(TAG, hasOwnDns
      ? '沿用配置自带 DNS，并补全 proxy-server-nameserver'
      : '配置未启用可用 DNS，已改用内置 DNS（fake-ip + 国内 DoH）');
    if (rawConfig['sniffer'] === undefined || rawConfig['sniffer'] === null) {
      rawConfig['sniffer'] = defaultSnifferConfig();
    }

    // 国内直连规则只在规则模式生效，开启后优先于宽泛国内分类规则。
    if (appliedMode === 'rule' && this.optionState.domesticDirect !== false) {
      this.injectDomesticDirectRules(rawConfig);
    }

    const selectedMap: Record<string, string> = await this.loadSelectedMap(profileId);
    const params: ConfigExtendedParams = {
      'is-patch': false,
      'is-compatible': true,
      'selected-map': selectedMap,
      // 配置自带 dns 段时交给内核沿用配置本身的 DNS，否则用上面补的默认值覆盖。
      'override-dns': !hasOwnDns,
      'test-url': DEFAULT_TEST_URL
    };
    const updateRequest: UpdateConfigRequest = {
      'profile-id': profileId,
      config: rawConfig,
      params
    };
    lap('selectedMap');
    const encodedRequest: string = JSON.stringify(updateRequest);
    lap('stringify');
    const result: string = await updateConfig(encodedRequest);
    lap('nativeUpdate');
    // 两代内核的成功返回值不同：仓库内 shipped 版返回空串，用本仓库 Go 源码重编后返回
    // {"status":"valid"}。只把 {"status":"invalid"...} 当失败，两种产物都能跑。
    if (result.length > 0 && result.indexOf('"status":"invalid"') >= 0) {
      throw new Error('配置加载失败: ' + result);
    }
    if (this.optionState.dns) {
      await updateDns(this.optionState.dns);
    }
    this.currentMode = appliedMode;
    this.loadedProfileId = profileId;
    // 记下这份配置是按哪组运行参数生成的，连接时用它判断能不能跳过重载。
    this.loadedOptionsSig = optionsSignature(this.optionState);
    return '{"status":"ok"}';
  }

  /** 在宽泛国内分类规则之前补国内直连，保留此前的具体域名规则。 */
  private injectDomesticDirectRules(config: Record<string, Object | undefined>): void {
    const value = config['rules'];
    if (value === undefined || value === null) {
      return;
    }
    const rules = value as string[];
    if (!Array.isArray(rules)) {
      return;
    }
    const result = applyDomesticDirectRules(rules);
    if (result.insertedRules.length === 0) {
      return;
    }
    config['rules'] = result.rules;
    console.info(TAG, '已注入国内直连规则: ' + result.insertedRules.join(' | '));
    if (result.uncertainChinaRuleSet) {
      console.warn(TAG, '检测到名称含 CN/China 的 RULE-SET，已在该规则前插入国内直连规则；请检查复杂规则集是否包含自定义例外');
    }
  }

  /** 判断配置里的 dns 段是否真的可用：必须显式开启，且至少配置了一个 nameserver。 */
  private hasUsableDns(value: Object | undefined): boolean {
    if (value === undefined || value === null) {
      return false;
    }
    const dns = value as Record<string, Object | undefined>;
    // 订阅里常见 enable: false，或只写了 enhanced-mode 却没开 DNS，这些都不能用。
    if (String(dns['enable']) !== 'true') {
      return false;
    }
    const nameservers = dns['nameserver'] as Object[];
    return Array.isArray(nameservers) && nameservers.length > 0;
  }

  /** 配置自带 DNS 时补上 proxy-server-nameserver，避免节点域名解析请求绕回隧道自身。 */
  private ensureProxyServerNameserver(value: Object | undefined): Record<string, Object | undefined> {
    const dns = (value ?? {}) as Record<string, Object | undefined>;
    const existing = dns['proxy-server-nameserver'] as Object[];
    if (Array.isArray(existing) && existing.length > 0) {
      return dns;
    }
    const defaults = defaultDnsConfig();
    dns['proxy-server-nameserver'] = defaults['proxy-server-nameserver'];
    if (dns['default-nameserver'] === undefined) {
      dns['default-nameserver'] = defaults['default-nameserver'];
    }
    return dns;
  }

  private async loadSelectedMap(profileId: string): Promise<Record<string, string>> {
    try {
      const content = await fileIo.readText(`${this.context.filesDir}/profiles/index.json`);
      const store = JSON.parse(content) as ProfileSelectionStore;
      const profile = store.profiles.find((item: ProfileSelectionEntry) => item.uid === profileId);
      return profile?.proxySelected ?? {};
    } catch (error) {
      console.warn(TAG, '读取节点选择失败，将使用配置默认值: ' + (error as Error).message);
      return {};
    }
  }

  private async testDelay(proxyName: string): Promise<string> {
    return asyncTestDelay(JSON.stringify({
      'proxy-name': proxyName,
      timeout: 5000,
      'test-url': DEFAULT_TEST_URL
    } as DelayRequest));
  }

  private async testDelayBatch(request: RpcRequest): Promise<string> {
    const encoded = this.stringParam(request, 0, '代理节点列表');
    const names = JSON.parse(encoded) as string[];
    // 分批测速：上百节点同时发起会形成并发风暴，挤占内核 RPC 通道拖慢其它请求。
    const batchSize = 8;
    const delays: string[] = [];
    for (let i = 0; i < names.length; i += batchSize) {
      const chunk = names.slice(i, i + batchSize);
      const results = await Promise.all(chunk.map(async (name: string) => this.testDelay(name)));
      for (const result of results) {
        delays.push(result);
      }
    }
    return '[' + delays.join(',') + ']';
  }

  private observeLogs(client: socket.LocalSocketConnection): void {
    startLog((_message: string, value: string) => {
      this.sendClient(client, {
        key: 0,
        method: RpcMethod.SetLogObserver,
        result: value
      }).catch((error: Error) => {
        console.error(TAG, '推送日志失败: ' + error.message);
      });
    });
  }

  private stringParam(request: RpcRequest, index: number, name: string): string {
    const value = request.params[index];
    if (typeof value !== 'string' || value.length === 0) {
      throw new Error(name + '不能为空');
    }
    return value;
  }

}
