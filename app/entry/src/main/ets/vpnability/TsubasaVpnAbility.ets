import { VpnExtensionAbility, vpnExtension } from '@kit.NetworkKit';
import { Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import tsubasaCore from 'libtsubasa_napi.so';
import { parseBundleListText, resolveDnsServers } from '../common/AppRules';
import {
  getActiveNode,
  loadAppConfig,
  ParsedLink,
  readProbeRequestToken,
  StartResult,
  TunnelStatus,
  writeStatusError,
  writeStatusSnapshot
} from '../common/VpnStore';

const DOMAIN = 0x3201;
const TAG = 'TsubasaVpnAbility';

export default class TsubasaVpnAbility extends VpnExtensionAbility {
  private vpnConnection: vpnExtension.VpnConnection | null = null;
  private statusTimer: number = -1;
  private lastProbeToken: number = 0;
  private probeBusy: boolean = false;

  onCreate(want: Want): void {
    hilog.info(DOMAIN, TAG, 'TsubasaVpnAbility onCreate');
    this.startVpn(want).catch((err: Error) => {
      const msg = err?.message ?? JSON.stringify(err);
      hilog.error(DOMAIN, TAG, 'startVpn failed: %{public}s', msg);
      writeStatusError(this.context, msg);
    });
  }

  onDestroy(): void {
    hilog.info(DOMAIN, TAG, 'TsubasaVpnAbility onDestroy');
    this.stopStatusTimer();
    try {
      tsubasaCore.stop();
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'tsubasaCore.stop error: %{public}s', JSON.stringify(e));
    }
    if (this.vpnConnection !== null) {
      this.vpnConnection.destroy().catch((err: Error) => {
        hilog.error(DOMAIN, TAG, 'vpnConnection.destroy error: %{public}s', err.message);
      });
      this.vpnConnection = null;
    }
    writeStatusSnapshot(this.context, { running: false });
  }

  private startStatusTimer(): void {
    this.stopStatusTimer();
    this.lastProbeToken = readProbeRequestToken(this.context);
    this.publishStatus();
    this.statusTimer = setInterval(() => {
      this.publishStatus();
      this.checkProbeRequest();
    }, 500);
  }

  private checkProbeRequest(): void {
    if (this.probeBusy) {
      return;
    }
    const token = readProbeRequestToken(this.context);
    if (token > 0 && token !== this.lastProbeToken) {
      this.lastProbeToken = token;
      this.probeBusy = true;
      hilog.info(DOMAIN, TAG, 'Running tunnel probe token=%{public}d', token);
      tsubasaCore.probe().then(() => {
        this.publishStatus();
      }).catch((err: Error) => {
        hilog.error(DOMAIN, TAG, 'tunnel probe failed: %{public}s', err?.message ?? JSON.stringify(err));
      }).finally(() => {
        this.probeBusy = false;
      });
    }
  }

  private stopStatusTimer(): void {
    if (this.statusTimer !== -1) {
      clearInterval(this.statusTimer);
      this.statusTimer = -1;
    }
  }

  private publishStatus(): void {
    try {
      const st = JSON.parse(tsubasaCore.status()) as TunnelStatus;
      writeStatusSnapshot(this.context, st);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'publishStatus failed: %{public}s', JSON.stringify(e));
    }
  }

  private async startVpn(want: Want): Promise<void> {
    writeStatusSnapshot(this.context, { running: false, last_error: '' });

    const appCfg = loadAppConfig(this.context);
    let uri = '';
    if (want.parameters && typeof want.parameters['uri'] === 'string') {
      uri = (want.parameters['uri'] as string).trim();
    }
    if (!uri) {
      const active = getActiveNode(appCfg);
      uri = active ? active.uri : '';
    }
    if (!uri) {
      throw new Error('请先在「节点」页添加并选中一个 tsubasa:// 节点');
    }

    const parsed = JSON.parse(tsubasaCore.parseLink(uri)) as ParsedLink;
    if (!parsed.ok || !parsed.tun_ip) {
      throw new Error(parsed.error ?? '节点链接解析失败');
    }

    const tunIp = parsed.tun_ip;
    const prefixLen = parsed.tun_prefix_len ?? 24;
    const selfBundle = this.context.applicationInfo.name;
    const dnsServers = resolveDnsServers(appCfg.dnsPreset);

    this.vpnConnection = vpnExtension.createVpnConnection(this.context);

    const config: vpnExtension.VpnConfig = {
      addresses: [
        {
          address: {
            address: tunIp,
            family: 1
          },
          prefixLength: prefixLen
        }
      ],
      routes: [
        {
          interface: '',
          destination: {
            address: {
              address: '0.0.0.0',
              family: 1
            },
            prefixLength: 0
          },
          gateway: {
            address: '0.0.0.0',
            family: 1
          },
          hasGateway: false,
          isDefaultRoute: true
        }
      ],
      dnsAddresses: dnsServers,
      mtu: 1400,
      isIPv4Accepted: true,
      isIPv6Accepted: false,
      isBlocking: false
    };

    if (appCfg.routeMode === 'proxy_only') {
      const trusted = parseBundleListText(appCfg.proxyOnlyText).filter((b: string) => b !== selfBundle);
      if (trusted.length === 0) {
        throw new Error('「仅代理指定 App」模式下请至少填写一个目标 App 包名');
      }
      config.trustedApplications = trusted;
      hilog.info(DOMAIN, TAG, 'VPN mode=proxy_only trusted=%{public}d', trusted.length);
    } else if (appCfg.routeMode === 'bypass_cn') {
      const blocked: Array<string> = [selfBundle];
      const extras = appCfg.bypassApps.concat(parseBundleListText(appCfg.customBypassText));
      for (let i = 0; i < extras.length; i++) {
        const b = extras[i].trim();
        if (b.length > 0 && blocked.indexOf(b) === -1) {
          blocked.push(b);
        }
      }
      config.blockedApplications = blocked;
      hilog.info(DOMAIN, TAG, 'VPN mode=bypass_cn blocked=%{public}d', blocked.length);
    } else {
      config.blockedApplications = [selfBundle];
      hilog.info(DOMAIN, TAG, 'VPN mode=global');
    }

    const tunFd = await this.vpnConnection.create(config);
    hilog.info(DOMAIN, TAG, 'VPN TUN created fd=%{public}d ip=%{public}s/%{public}d', tunFd, tunIp, prefixLen);

    const startResp = JSON.parse(tsubasaCore.start(tunFd, uri, appCfg.enableStreams)) as StartResult;
    if (!startResp.ok) {
      await this.vpnConnection.destroy();
      this.vpnConnection = null;
      throw new Error(startResp.error ?? 'Tsubasa 内核启动失败');
    }
    hilog.info(DOMAIN, TAG, 'Tsubasa tunnel started: %{public}s', startResp.server ?? '');
    this.startStatusTimer();
  }
}
