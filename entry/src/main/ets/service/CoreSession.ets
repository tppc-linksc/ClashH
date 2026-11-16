import { common, Want } from '@kit.AbilityKit';
import { vpnExtension } from '@kit.NetworkKit';
import { ClashClient, ClashClientState, RpcMethod } from 'proxy_core';
import { loadRuntimeSettings } from './RuntimeSettings';

/** QueryTunnelState 的响应结构，与 ClashVpnAbility 保持一致。 */
interface TunnelState {
  running: boolean;
  profileId?: string;
  optionsSig?: string;
}

/**
 * 确保 UI 能访问 mihomo 内核。
 * 这里只启动 VPN 扩展进程并加载配置，不调用 StartClash，因此不会创建 TUN。
 *
 * 内核已经应用过同一份配置时默认跳过 Load：运行中重载会独占内核锁，
 * 期间所有 RPC 都会排队，代理页切进来就会等到超时（"请求超时: Load"）。
 * 配置内容变了（切换/更新订阅）时由调用方传 forceReload。
 */
export async function ensureCoreProfile(context: common.UIAbilityContext, profileUid: string,
  forceReload: boolean = false): Promise<ClashClient> {
  if (profileUid.length === 0) {
    throw new Error('请先导入并选择一个配置');
  }
  const client = ClashClient.getInstance();
  if (client.getState() !== ClashClientState.Connected) {
    const want: Want = {
      bundleName: context.applicationInfo.name,
      abilityName: 'ClashVpnAbility',
      parameters: { requestId: Date.now(), previewOnly: true }
    };
    await vpnExtension.startVpnExtensionAbility(want);
    await connectCore(client, context);
  }
  if (!forceReload && await isProfileLoaded(client, profileUid)) {
    return client;
  }
  await client.request(RpcMethod.Load, [profileUid], 30000);
  return client;
}

/** 查询内核当前已应用的配置。查询失败时按“未加载”处理，让调用方照常 Load。 */
export async function isProfileLoaded(client: ClashClient, profileUid: string): Promise<boolean> {
  try {
    const raw = await client.request(RpcMethod.QueryTunnelState, [], 5000);
    const state = JSON.parse(raw) as TunnelState;
    return state.profileId === profileUid;
  } catch (error) {
    console.warn('[CoreSession] 查询内核状态失败，按未加载处理: ' + (error as Error).message);
    return false;
  }
}

async function connectCore(client: ClashClient, context: common.UIAbilityContext): Promise<void> {
  let lastMessage = '内核服务尚未就绪';
  for (let attempt = 0; attempt < 40; attempt++) {
    try {
      await client.connect(context);
      return;
    } catch (error) {
      lastMessage = (error as Error).message;
      // 扩展进程冷启动通常 200~400ms：前几次间隔短一点，早连上就少等一截。
      await new Promise<void>((resolve: () => void) => setTimeout(resolve, attempt < 8 ? 50 : 150));
    }
  }
  throw new Error(lastMessage);
}

/**
 * 首页预热：在用户还没点「连接」之前，先把 VPN 扩展进程拉起来、连上 Socket、
 * 并把当前配置 + 运行参数应用好。之后点连接只剩 StartClash（建 TUN），
 * 实测总耗时从 ~1.7s 降到 ~0.3s。
 *
 * 只做 Load 不调 StartClash，因此不会创建 TUN、不会弹 VPN 授权框，
 * 与代理页进入时的预热是同一条路径。
 */
let warmUpPromise: Promise<void> | null = null;

/** 等待正在进行的预热结束（没有预热或已结束时立即返回）。 */
export function awaitWarmUp(): Promise<void> {
  return warmUpPromise ?? Promise.resolve();
}

/** 断开连接后重置预热状态，让回到前台时能重新预热一次（否则本次进程内只有首次预热生效）。 */
export function resetWarmUp(): void {
  warmUpPromise = null;
}

export function warmUpCore(context: common.UIAbilityContext, profileUid: string): void {
  if (warmUpPromise !== null || profileUid.length === 0) {
    return;
  }
  const client = ClashClient.getInstance();
  warmUpPromise = (async (): Promise<void> => {
    try {
      if (client.getState() !== ClashClientState.Connected) {
        const want: Want = {
          bundleName: context.applicationInfo.name,
          abilityName: 'ClashVpnAbility',
          parameters: { requestId: Date.now(), previewOnly: true }
        };
        await vpnExtension.startVpnExtensionAbility(want);
        await connectCore(client, context);
      }
      const settings = await loadRuntimeSettings(context);
      // 预热阶段就带上运行参数，连接时参数没变才能跳过 Load。
      await client.request(RpcMethod.SetOptionState, [JSON.stringify(settings), true], 5000);
      if (!(await isProfileLoaded(client, profileUid))) {
        await client.request(RpcMethod.Load, [profileUid], 30000);
      }
    } catch (error) {
      // 预热失败不影响后续连接：连接流程发现未连上会自己重来一次。
      console.warn('[CoreSession] 内核预热失败: ' + (error as Error).message);
    }
  })();
}
