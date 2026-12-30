import { vpnExtension } from '@kit.NetworkKit';
import { common, Want } from '@kit.AbilityKit';
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import tsubasaCore from 'libtsubasa_napi.so';
import { AppPreset, CN_APP_PRESETS, defaultBypassBundles, DNS_PRESETS, DnsPreset } from '../common/AppRules';
import {
  AppConfig,
  createDefaultConfig,
  formatBytes,
  formatSpeed,
  formatUptime,
  getActiveNode,
  loadAppConfig,
  NodeItem,
  ParsedLink,
  readStatusSnapshot,
  requestTunnelProbe,
  RouteMode,
  saveAppConfig,
  TunnelStatus,
  writeStatusSnapshot
} from '../common/VpnStore';

@Component
struct MetricCard {
  @Prop label: string = '';
  @Prop value: string = '';
  @Prop sub: string = '';

  build() {
    Column({ space: 4 }) {
      Text(this.label)
        .fontSize(12)
        .fontColor('#6B7280')
      Text(this.value)
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .fontColor('#111827')
      if (this.sub) {
        Text(this.sub)
          .fontSize(11)
          .fontColor('#9CA3AF')
      }
    }
    .alignItems(HorizontalAlign.Start)
    .padding(14)
    .width('48%')
    .backgroundColor('#FFFFFF')
    .borderRadius(14)
  }
}

@Entry
@Component
struct Index {
  @State currentTab: number = 0;
  @State config: AppConfig = createDefaultConfig();
  @State status: TunnelStatus = { running: false };
  @State busy: boolean = false;
  @State probing: boolean = false;
  @State configDirty: boolean = false;
  @State errorMsg: string = '';
  @State toastMsg: string = '';

  // Node import input state
  @State importText: string = '';
  @State importHint: string = '';

  private timerId: number = -1;
  private toastTimerId: number = -1;
  private probeRequestedAt: number = 0;

  private getAppCtx(): common.UIAbilityContext {
    return getContext(this) as common.UIAbilityContext;
  }

  private hideKeyboard(): void {
    try {
      this.getUIContext().getFocusController().clearFocus();
    } catch (_e) {
      // ignore
    }
  }

  private showToast(msg: string): void {
    this.toastMsg = msg;
    if (this.toastTimerId !== -1) {
      clearTimeout(this.toastTimerId);
    }
    this.toastTimerId = setTimeout(() => {
      this.toastMsg = '';
      this.toastTimerId = -1;
    }, 2600);
  }

  aboutToAppear(): void {
    const loaded = loadAppConfig(this.getAppCtx());
    // Fill parsed metadata if migrated from legacy URI
    for (let i = 0; i < loaded.nodes.length; i++) {
      const n = loaded.nodes[i];
      if (!n.server && n.uri) {
        try {
          const parsed = JSON.parse(tsubasaCore.parseLink(n.uri)) as ParsedLink;
          if (parsed.ok) {
            n.name = parsed.name ?? n.name;
            n.server = parsed.server ?? '';
            n.wireMode = parsed.wire_mode ?? 'UDP';
            n.tunIp = parsed.tun_ip ?? '10.9.0.2';
            n.tunPrefixLen = parsed.tun_prefix_len ?? 24;
          }
        } catch (_e) {
          // ignore
        }
      }
    }
    this.config = loaded;
    this.pollStatus();
    this.timerId = setInterval(() => {
      this.pollStatus();
    }, 500);
  }

  aboutToDisappear(): void {
    if (this.timerId !== -1) {
      clearInterval(this.timerId);
      this.timerId = -1;
    }
    if (this.toastTimerId !== -1) {
      clearTimeout(this.toastTimerId);
      this.toastTimerId = -1;
    }
  }

  onPageShow(): void {
    this.pollStatus();
  }

  private persistConfig(next: AppConfig): void {
    this.config = {
      nodes: next.nodes.slice(),
      activeNodeId: next.activeNodeId,
      routeMode: next.routeMode,
      bypassApps: next.bypassApps.slice(),
      customBypassText: next.customBypassText,
      proxyOnlyText: next.proxyOnlyText,
      dnsPreset: next.dnsPreset,
      enableStreams: next.enableStreams
    };
    try {
      saveAppConfig(this.getAppCtx(), this.config);
    } catch (_e) {
      // ignore
    }
  }

  private pollStatus(): void {
    const st = readStatusSnapshot(this.getAppCtx());
    this.status = st;
    if (st.last_error && !st.running) {
      this.errorMsg = st.last_error;
    } else if (st.running) {
      this.errorMsg = '';
    }
    if (!st.running) {
      this.probing = false;
      this.configDirty = false;
    } else if (this.probing && st.probe?.tested_at && st.probe.tested_at >= this.probeRequestedAt) {
      this.probing = false;
    } else if (this.probing && (Date.now() - this.probeRequestedAt) > 14000) {
      this.probing = false;
    }
  }

  private delay(ms: number): Promise<void> {
    return new Promise<void>((resolve) => {
      setTimeout(() => {
        resolve();
      }, ms);
    });
  }

  private async reconnectVpn(): Promise<void> {
    this.hideKeyboard();
    if (this.busy) {
      return;
    }
    const ctx = this.getAppCtx();
    const active = getActiveNode(this.config);
    if (!active) {
      this.showToast('请先选择一个有效节点');
      return;
    }
    this.busy = true;
    this.errorMsg = '';
    try {
      const want = this.buildVpnWant(ctx, active.uri);
      if (this.status.running) {
        await vpnExtension.stopVpnExtensionAbility(want);
        writeStatusSnapshot(ctx, { running: false, logs: this.status.logs });
        await this.delay(380);
      }
      saveAppConfig(ctx, this.config);
      this.configDirty = false;
      writeStatusSnapshot(ctx, { running: false, last_error: '', logs: this.status.logs });
      await vpnExtension.startVpnExtensionAbility(want);
      this.pollStatus();
      this.showToast('正在重新连接...');
    } catch (e) {
      const err = e as BusinessError;
      this.errorMsg = `重连失败 (${err.code ?? 'ERR'}): ${err.message ?? JSON.stringify(e)}`;
    } finally {
      this.busy = false;
    }
  }

  private triggerProbe(): void {
    if (!this.status.running || this.probing) {
      return;
    }
    try {
      this.probeRequestedAt = requestTunnelProbe(this.getAppCtx());
      this.probing = true;
      this.showToast('正在经由隧道探测连通性...');
    } catch (e) {
      this.showToast(`触发探测失败: ${e instanceof Error ? e.message : JSON.stringify(e)}`);
    }
  }

  private async importFromClipboard(): Promise<void> {
    this.hideKeyboard();
    try {
      const sysBoard = pasteboard.getSystemPasteboard();
      const data = await sysBoard.getData();
      const text = data.getPrimaryText();
      if (!text || !text.trim()) {
        this.showToast('剪贴板为空');
        return;
      }
      this.importText = text.trim();
      this.importNodesFromText();
    } catch (e) {
      const err = e as BusinessError;
      this.importHint = `读取剪贴板失败: ${err?.message ?? JSON.stringify(e)}`;
    }
  }

  private buildVpnWant(ctx: common.UIAbilityContext, uri: string): Want {
    return {
      deviceId: '',
      bundleName: ctx.applicationInfo.name,
      abilityName: 'TsubasaVpnAbility',
      parameters: {
        uri: uri
      }
    };
  }

  private async toggleVpn(): Promise<void> {
    this.hideKeyboard();
    if (this.busy) {
      return;
    }
    const ctx = this.getAppCtx();
    const active = getActiveNode(this.config);

    if (!this.status.running && !active) {
      this.currentTab = 1;
      this.showToast('请先添加至少一个 tsubasa:// 节点');
      return;
    }

    this.busy = true;
    this.errorMsg = '';
    try {
      const uri = active ? active.uri : '';
      const want = this.buildVpnWant(ctx, uri);
      if (this.status.running) {
        await vpnExtension.stopVpnExtensionAbility(want);
        this.configDirty = false;
        writeStatusSnapshot(ctx, { running: false, logs: this.status.logs });
      } else {
        saveAppConfig(ctx, this.config);
        this.configDirty = false;
        writeStatusSnapshot(ctx, { running: false, last_error: '', logs: this.status.logs });
        await vpnExtension.startVpnExtensionAbility(want);
      }
      this.pollStatus();
    } catch (e) {
      const err = e as BusinessError;
      this.errorMsg = `操作失败 (${err.code ?? 'ERR'}): ${err.message ?? JSON.stringify(e)}`;
    } finally {
      this.busy = false;
    }
  }

  private importNodesFromText(): void {
    this.hideKeyboard();
    const lines = this.importText.split(/\r?\n/);
    let added = 0;
    let firstErr = '';
    const nextNodes = this.config.nodes.slice();
    let nextActive = this.config.activeNodeId;

    for (let i = 0; i < lines.length; i++) {
      const line = lines[i].trim();
      if (!line || !line.startsWith('tsubasa://')) {
        continue;
      }
      try {
        const parsed = JSON.parse(tsubasaCore.parseLink(line)) as ParsedLink;
        if (!parsed.ok) {
          if (!firstErr) {
            firstErr = parsed.error ?? '链接格式错误';
          }
          continue;
        }
        // Replace existing node with same server+name or append new
        let existingIdx = -1;
        for (let j = 0; j < nextNodes.length; j++) {
          if (nextNodes[j].uri === line) {
            existingIdx = j;
            break;
          }
        }
        const id = existingIdx >= 0 ? nextNodes[existingIdx].id : `node_${Date.now()}_${i}`;
        const item: NodeItem = {
          id: id,
          name: parsed.name ?? parsed.server ?? 'Tsubasa 节点',
          uri: line,
          server: parsed.server ?? '',
          wireMode: parsed.wire_mode ?? 'UDP',
          tunIp: parsed.tun_ip ?? '10.9.0.2',
          tunPrefixLen: parsed.tun_prefix_len ?? 24
        };
        if (existingIdx >= 0) {
          nextNodes[existingIdx] = item;
        } else {
          nextNodes.push(item);
        }
        nextActive = id;
        added++;
      } catch (e) {
        if (!firstErr) {
          firstErr = e instanceof Error ? e.message : JSON.stringify(e);
        }
      }
    }

    if (added > 0) {
      const next = this.config;
      next.nodes = nextNodes;
      next.activeNodeId = nextActive;
      this.persistConfig(next);
      this.importText = '';
      this.importHint = '';
      this.showToast(`已导入 ${added} 个节点并设为当前`);
    } else {
      this.importHint = firstErr || '未识别到有效的 tsubasa:// 链接';
    }
  }

  private selectNode(nodeId: string): void {
    const next = this.config;
    next.activeNodeId = nodeId;
    this.persistConfig(next);
    if (this.status.running) {
      this.configDirty = true;
      this.showToast('已切换节点，点「一键重连」生效');
    } else {
      this.showToast('已选中节点');
    }
  }

  private deleteNode(nodeId: string): void {
    const filtered = this.config.nodes.filter((n: NodeItem) => n.id !== nodeId);
    const next = this.config;
    next.nodes = filtered;
    if (next.activeNodeId === nodeId) {
      next.activeNodeId = filtered.length > 0 ? filtered[0].id : '';
    }
    this.persistConfig(next);
    this.showToast('已删除节点');
  }

  private setRouteMode(mode: RouteMode): void {
    const next = this.config;
    next.routeMode = mode;
    this.persistConfig(next);
    if (this.status.running) {
      this.configDirty = true;
      this.showToast('分流模式已保存，点「一键重连」生效');
    }
  }

  private toggleBypassApp(bundleName: string): void {
    const list = this.config.bypassApps.slice();
    const idx = list.indexOf(bundleName);
    if (idx >= 0) {
      list.splice(idx, 1);
    } else {
      list.push(bundleName);
    }
    const next = this.config;
    next.bypassApps = list;
    this.persistConfig(next);
    if (this.status.running) {
      this.configDirty = true;
    }
  }

  private setBypassAppsBulk(bundles: Array<string>, label: string): void {
    const next = this.config;
    next.bypassApps = bundles.slice();
    this.persistConfig(next);
    if (this.status.running) {
      this.configDirty = true;
    }
    this.showToast(label);
  }

  private setDnsPreset(presetId: string): void {
    const next = this.config;
    next.dnsPreset = presetId;
    this.persistConfig(next);
    if (this.status.running) {
      this.configDirty = true;
      this.showToast('DNS 已保存，点「一键重连」生效');
    }
  }

  private setStreamsEnabled(enabled: boolean): void {
    const next = this.config;
    next.enableStreams = enabled;
    this.persistConfig(next);
    if (this.status.running) {
      this.configDirty = true;
      this.showToast(enabled ? '已开启 Streams 流模式，点「一键重连」生效' : '已切换为包模式，点「一键重连」生效');
    }
  }

  private streamsBadgeText(): string {
    if (this.status.running) {
      if (this.status.streams_active) {
        return `Streams 流模式 · ${this.status.streams_open ?? 0} 流`;
      }
      if (this.status.streams_enabled && !this.status.secured) {
        return 'Streams 就绪（握手中）';
      }
      return '包模式';
    }
    return this.config.enableStreams ? 'Streams 流模式' : '包模式';
  }

  private routeModeLabel(mode: RouteMode): string {
    if (mode === 'bypass_cn') {
      return '绕过国内常用 App';
    }
    if (mode === 'proxy_only') {
      return '仅代理指定 App';
    }
    return '全局代理';
  }

  @Builder
  private connectTab() {
    Scroll() {
      Column({ space: 14 }) {
        // Top status hero card
        Column({ space: 14 }) {
          Row() {
            Column({ space: 4 }) {
              Text('Yamabiko')
                .fontSize(24)
                .fontWeight(FontWeight.Bold)
                .fontColor('#111827')
              Text('Tsubasa FEC / HARQ · HarmonyOS')
                .fontSize(12)
                .fontColor('#6B7280')
            }
            .alignItems(HorizontalAlign.Start)

            Blank()

            Text(this.status.running ? (this.status.secured ? '已加密连接' : '握手中...') : '未连接')
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.status.running ? '#065F46' : '#4B5563')
              .backgroundColor(this.status.running ? '#D1FAE5' : '#F3F4F6')
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .borderRadius(999)
          }
          .width('100%')

          // Active node summary row
          Row({ space: 10 }) {
            Column({ space: 4 }) {
              Text(getActiveNode(this.config)?.name ?? '未选择节点')
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor('#111827')
                .maxLines(1)
              Text(
                getActiveNode(this.config)
                  ? `${getActiveNode(this.config)!.server} · ${getActiveNode(this.config)!.wireMode}`
                  : '点右侧去「节点」页粘贴 tsubasa:// 链接'
              )
                .fontSize(12)
                .fontColor('#6B7280')
                .maxLines(1)
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            Text('切换')
              .fontSize(12)
              .fontColor('#065F46')
              .padding({ left: 10, right: 10, top: 6, bottom: 6 })
              .backgroundColor('#ECFDF5')
              .borderRadius(8)
              .onClick(() => {
                this.currentTab = 1;
              })
          }
          .width('100%')
          .padding(12)
          .backgroundColor('#F9FAFB')
          .borderRadius(12)

          // Connect / Reconnect action row
          Row({ space: 10 }) {
            Button(this.busy ? '处理中...' : (this.status.running ? '断开 Tsubasa VPN' : '启动 Tsubasa VPN'))
              .layoutWeight(1)
              .height(50)
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor('#FFFFFF')
              .backgroundColor(this.status.running ? '#DC2626' : '#0F766E')
              .borderRadius(12)
              .enabled(!this.busy)
              .onClick(() => {
                this.toggleVpn();
              })

            if (this.status.running) {
              Button('重连')
                .width(84)
                .height(50)
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor('#065F46')
                .backgroundColor('#D1FAE5')
                .borderRadius(12)
                .enabled(!this.busy)
                .onClick(() => {
                  this.reconnectVpn();
                })
            }
          }
          .width('100%')

          // Route mode & streams quick pill
          Row({ space: 8 }) {
            Text(`分流：${this.routeModeLabel(this.config.routeMode)}`)
              .fontSize(12)
              .fontColor('#4B5563')
            Text(this.streamsBadgeText())
              .fontSize(11)
              .fontWeight(FontWeight.Medium)
              .fontColor(
                (this.status.running ? this.status.streams_active : this.config.enableStreams) ? '#065F46' : '#4B5563'
              )
              .backgroundColor(
                (this.status.running ? this.status.streams_active : this.config.enableStreams) ? '#ECFDF5' : '#F3F4F6'
              )
              .padding({ left: 8, right: 8, top: 3, bottom: 3 })
              .borderRadius(999)
            Blank()
            Text(this.status.running ? `在线 ${formatUptime(this.status.uptime_sec ?? 0)}` : '设置 >')
              .fontSize(12)
              .fontColor('#0F766E')
              .onClick(() => {
                if (!this.status.running) {
                  this.currentTab = 2;
                }
              })
          }
          .width('100%')
        }
        .padding(16)
        .width('100%')
        .backgroundColor('#FFFFFF')
        .borderRadius(16)

        if (this.errorMsg) {
          Text(this.errorMsg)
            .width('100%')
            .fontSize(13)
            .fontColor('#991B1B')
            .backgroundColor('#FEE2E2')
            .padding(12)
            .borderRadius(12)
        }

        // Speed metrics
        Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween }) {
          MetricCard({
            label: '实时上传',
            value: this.status.running ? formatSpeed(this.status.up_bps ?? 0) : '0 B/s',
            sub: `累计 ${formatBytes(this.status.bytes_up ?? 0)}`
          })
          MetricCard({
            label: '实时下载',
            value: this.status.running ? formatSpeed(this.status.down_bps ?? 0) : '0 B/s',
            sub: `累计 ${formatBytes(this.status.bytes_down ?? 0)}`
          })
        }
        .width('100%')

        // Link quality metrics
        Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween }) {
          MetricCard({
            label: '实时 / 最低延迟',
            value: this.status.running
              ? `${this.status.last_rtt_ms ?? 0} / ${this.status.min_rtt_ms ?? 0} ms`
              : '--',
            sub: this.status.running
              ? (this.status.streams_active
                ? `Streams TCP 累计 ${this.status.streams_tcp_total ?? 0} 条`
                : `TUN ${this.status.tun_ip ?? ''}`)
              : '待连接'
          })
          MetricCard({
            label: '丢包 / FEC 恢复',
            value: this.status.running
              ? `${(this.status.loss_pct ?? 0).toFixed(1)}% / ${this.status.fec_recovered ?? 0}`
              : '--',
            sub: this.status.running ? `已送达 ${this.status.delivered ?? 0} 包` : '前向纠错就绪'
          })
        }
        .width('100%')

        // Tunnel connectivity & exit IP probe card
        Column({ space: 10 }) {
          Row({ space: 10 }) {
            Column({ space: 3 }) {
              Text('隧道连通性检测')
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor('#111827')
              Text('经由 Tsubasa 隧道实测 Google 204 与真实出口 IP')
                .fontSize(11)
                .fontColor('#6B7280')
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            Button(this.probing ? '探测中...' : '立即检测')
              .height(34)
              .fontSize(12)
              .fontColor('#FFFFFF')
              .backgroundColor(this.status.running ? '#0F766E' : '#9CA3AF')
              .borderRadius(8)
              .enabled(this.status.running && !this.probing)
              .onClick(() => {
                this.triggerProbe();
              })
          }
          .width('100%')

          if (this.status.running && this.status.probe) {
            Row({ space: 10 }) {
              Text(
                this.status.probe.google_ok
                  ? `Google 畅通 · ${this.status.probe.google_ms ?? 0} ms`
                  : (this.status.probe.error ?? '探测失败')
              )
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.status.probe.google_ok ? '#065F46' : '#B91C1C')
                .layoutWeight(1)

              if (this.status.probe.exit_ip) {
                Text(`出口 ${this.status.probe.exit_ip}`)
                  .fontSize(12)
                  .fontColor('#374151')
              }
            }
            .width('100%')
            .padding(10)
            .backgroundColor(this.status.probe.google_ok ? '#ECFDF5' : '#FEF2F2')
            .borderRadius(10)
          }
        }
        .alignItems(HorizontalAlign.Start)
        .padding(14)
        .width('100%')
        .backgroundColor('#FFFFFF')
        .borderRadius(14)
      }
      .padding(16)
      .width('100%')
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  private nodesTab() {
    Scroll() {
      Column({ space: 14 }) {
        // Import card
        Column({ space: 10 }) {
          Row() {
            Text('导入节点 (tsubasa://)')
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor('#111827')
            Blank()
            Text('收起键盘')
              .fontSize(12)
              .fontColor('#0F766E')
              .padding({ left: 8, right: 8, top: 4, bottom: 4 })
              .backgroundColor('#F0FDFA')
              .borderRadius(6)
              .onClick(() => {
                this.hideKeyboard();
              })
          }
          .width('100%')

          TextArea({
            text: this.importText,
            placeholder: '粘贴单条或多行 tsubasa://... 链接（支持 tsubasactl / yamabiko 链接）'
          })
            .height(96)
            .fontSize(13)
            .backgroundColor('#F9FAFB')
            .borderRadius(10)
            .enterKeyType(EnterKeyType.Done)
            .onSubmit(() => {
              this.hideKeyboard();
            })
            .onChange((val: string) => {
              this.importText = val;
              this.importHint = '';
            })

          if (this.importHint) {
            Text(this.importHint)
              .fontSize(12)
              .fontColor('#B91C1C')
          }

          Row({ space: 10 }) {
            PasteButton({ text: PasteDescription.PASTE })
              .height(40)
              .fontSize(13)
              .fontColor('#065F46')
              .backgroundColor('#D1FAE5')
              .borderRadius(10)
              .onClick((_event: ClickEvent, result: PasteButtonOnClickResult) => {
                if (result === PasteButtonOnClickResult.SUCCESS) {
                  this.importFromClipboard();
                } else {
                  this.showToast('未获剪贴板授权，请手动粘贴');
                }
              })

            Button('清空')
              .height(40)
              .fontSize(13)
              .fontColor('#4B5563')
              .backgroundColor('#F3F4F6')
              .borderRadius(10)
              .onClick(() => {
                this.importText = '';
                this.importHint = '';
                this.hideKeyboard();
              })

            Button('解析并保存')
              .layoutWeight(1)
              .height(40)
              .fontSize(14)
              .fontColor('#FFFFFF')
              .backgroundColor('#0F766E')
              .borderRadius(10)
              .onClick(() => {
                this.importNodesFromText();
              })
          }
          .width('100%')
        }
        .alignItems(HorizontalAlign.Start)
        .padding(16)
        .width('100%')
        .backgroundColor('#FFFFFF')
        .borderRadius(16)

        // Saved nodes list
        Text(`已保存节点 (${this.config.nodes.length})`)
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor('#374151')
          .width('100%')

        if (this.config.nodes.length === 0) {
          Text('暂无节点，请在上方粘贴 tsubasa:// 链接并保存')
            .fontSize(13)
            .fontColor('#9CA3AF')
            .padding(20)
            .width('100%')
            .textAlign(TextAlign.Center)
            .backgroundColor('#FFFFFF')
            .borderRadius(14)
        } else {
          ForEach(this.config.nodes, (item: NodeItem) => {
            Row({ space: 10 }) {
              Column({ space: 4 }) {
                Row({ space: 8 }) {
                  Text(item.name)
                    .fontSize(15)
                    .fontWeight(FontWeight.Medium)
                    .fontColor('#111827')
                  if (item.id === this.config.activeNodeId) {
                    Text('当前')
                      .fontSize(11)
                      .fontColor('#065F46')
                      .backgroundColor('#D1FAE5')
                      .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                      .borderRadius(6)
                  }
                }
                Text(`${item.server} · ${item.wireMode} · TUN ${item.tunIp}/${item.tunPrefixLen}`)
                  .fontSize(12)
                  .fontColor('#6B7280')
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              Text('删除')
                .fontSize(12)
                .fontColor('#DC2626')
                .padding({ left: 8, right: 8, top: 5, bottom: 5 })
                .backgroundColor('#FEF2F2')
                .borderRadius(6)
                .onClick(() => {
                  this.deleteNode(item.id);
                })
            }
            .padding(14)
            .width('100%')
            .backgroundColor('#FFFFFF')
            .borderRadius(14)
            .border({
              width: item.id === this.config.activeNodeId ? 1.5 : 0,
              color: '#0F766E'
            })
            .onClick(() => {
              this.selectNode(item.id);
            })
          }, (item: NodeItem) => item.id)
        }
      }
      .padding(16)
      .width('100%')
      .onClick(() => {
        this.hideKeyboard();
      })
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  private routeModeButton(mode: RouteMode, title: string, desc: string) {
    Row({ space: 10 }) {
      Column({ space: 3 }) {
        Text(title)
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.config.routeMode === mode ? '#065F46' : '#111827')
        Text(desc)
          .fontSize(12)
          .fontColor('#6B7280')
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Text(this.config.routeMode === mode ? '已选' : '选择')
        .fontSize(12)
        .fontColor(this.config.routeMode === mode ? '#FFFFFF' : '#4B5563')
        .backgroundColor(this.config.routeMode === mode ? '#0F766E' : '#F3F4F6')
        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
        .borderRadius(8)
    }
    .padding(12)
    .width('100%')
    .backgroundColor(this.config.routeMode === mode ? '#F0FDFA' : '#F9FAFB')
    .borderRadius(12)
    .border({
      width: this.config.routeMode === mode ? 1 : 0,
      color: '#0F766E'
    })
    .onClick(() => {
      this.setRouteMode(mode);
    })
  }

  @Builder
  private settingsTab() {
    Scroll() {
      Column({ space: 14 }) {
        // Split-app routing card
        Column({ space: 10 }) {
          Text('分应用路由模式（修改后重连生效）')
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor('#111827')

          this.routeModeButton(
            'bypass_cn',
            '绕过国内常用 App（推荐）',
            '微信、支付宝、淘宝、抖音等直连不走 VPN，其余走 Tsubasa'
          )
          this.routeModeButton(
            'proxy_only',
            '仅代理指定 App（白名单）',
            '只有下方填写的 App 走 VPN，微信等其他所有应用 100% 直连'
          )
          this.routeModeButton(
            'global',
            '全局代理',
            '所有应用流量走 Tsubasa 隧道（仅排除自身防回环）'
          )
        }
        .alignItems(HorizontalAlign.Start)
        .padding(16)
        .width('100%')
        .backgroundColor('#FFFFFF')
        .borderRadius(16)

        // Built-in CN apps checklist (when bypass_cn)
        if (this.config.routeMode === 'bypass_cn') {
          Column({ space: 10 }) {
            Row({ space: 6 }) {
              Text(`直连白名单 (${this.config.bypassApps.length}/${CN_APP_PRESETS.length})`)
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor('#111827')
                .layoutWeight(1)

              Text('全选')
                .fontSize(11)
                .fontColor('#065F46')
                .backgroundColor('#ECFDF5')
                .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                .borderRadius(6)
                .onClick(() => {
                  this.setBypassAppsBulk(CN_APP_PRESETS.map((p: AppPreset) => p.bundleName), '已全选国产 App');
                })
              Text('默认')
                .fontSize(11)
                .fontColor('#4B5563')
                .backgroundColor('#F3F4F6')
                .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                .borderRadius(6)
                .onClick(() => {
                  this.setBypassAppsBulk(defaultBypassBundles(), '已恢复默认白名单');
                })
              Text('清空')
                .fontSize(11)
                .fontColor('#B91C1C')
                .backgroundColor('#FEF2F2')
                .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                .borderRadius(6)
                .onClick(() => {
                  this.setBypassAppsBulk([], '已清空白名单');
                })
            }
            .width('100%')

            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(CN_APP_PRESETS, (app: AppPreset) => {
                Text(app.name)
                  .fontSize(12)
                  .fontColor(this.config.bypassApps.indexOf(app.bundleName) >= 0 ? '#065F46' : '#6B7280')
                  .backgroundColor(this.config.bypassApps.indexOf(app.bundleName) >= 0 ? '#D1FAE5' : '#F3F4F6')
                  .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                  .margin({ right: 8, bottom: 8 })
                  .borderRadius(999)
                  .onClick(() => {
                    this.toggleBypassApp(app.bundleName);
                  })
              }, (app: AppPreset) => app.bundleName)
            }
            .width('100%')

            Text('额外绕过包名（选填，逗号或换行分隔）')
              .fontSize(12)
              .fontColor('#6B7280')
            TextArea({
              text: this.config.customBypassText,
              placeholder: '例如: com.example.bankapp'
            })
              .height(64)
              .fontSize(12)
              .backgroundColor('#F9FAFB')
              .borderRadius(10)
              .onChange((val: string) => {
                const next = this.config;
                next.customBypassText = val;
                this.persistConfig(next);
              })
          }
          .alignItems(HorizontalAlign.Start)
          .padding(16)
          .width('100%')
          .backgroundColor('#FFFFFF')
          .borderRadius(16)
        }

        // Proxy-only whitelist input
        if (this.config.routeMode === 'proxy_only') {
          Column({ space: 8 }) {
            Text('仅走 VPN 的目标 App 包名（逗号或换行分隔）')
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor('#111827')
            TextArea({
              text: this.config.proxyOnlyText,
              placeholder: '例如: com.huawei.hmos.browser'
            })
              .height(84)
              .fontSize(13)
              .backgroundColor('#F9FAFB')
              .borderRadius(10)
              .onChange((val: string) => {
                const next = this.config;
                next.proxyOnlyText = val;
                this.persistConfig(next);
              })
          }
          .alignItems(HorizontalAlign.Start)
          .padding(16)
          .width('100%')
          .backgroundColor('#FFFFFF')
          .borderRadius(16)
        }

        // Streams acceleration toggle card
        Column({ space: 8 }) {
          Row({ space: 10 }) {
            Column({ space: 4 }) {
              Text('Streams 流加速模式（推荐）')
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor('#111827')
              Text('TCP 经内置 gVisor netstack 转 Tsubasa Streams，消除队头阻塞、提升高延迟带宽；UDP 走 FEC 包隧道。服务端不支持时自动回落包模式。')
                .fontSize(12)
                .fontColor('#6B7280')
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            Toggle({ type: ToggleType.Switch, isOn: this.config.enableStreams })
              .selectedColor('#0F766E')
              .onChange((isOn: boolean) => {
                this.setStreamsEnabled(isOn);
              })
          }
          .width('100%')
        }
        .alignItems(HorizontalAlign.Start)
        .padding(16)
        .width('100%')
        .backgroundColor('#FFFFFF')
        .borderRadius(16)

        // DNS selector
        Column({ space: 8 }) {
          Text('隧道 DNS 方案')
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor('#111827')

          ForEach(DNS_PRESETS, (dns: DnsPreset) => {
            Row() {
              Text(dns.label)
                .fontSize(13)
                .fontColor(this.config.dnsPreset === dns.id ? '#065F46' : '#374151')
                .layoutWeight(1)
              Text(this.config.dnsPreset === dns.id ? '●' : '○')
                .fontSize(14)
                .fontColor(this.config.dnsPreset === dns.id ? '#0F766E' : '#9CA3AF')
            }
            .padding(10)
            .width('100%')
            .backgroundColor(this.config.dnsPreset === dns.id ? '#F0FDFA' : '#F9FAFB')
            .borderRadius(10)
            .onClick(() => {
              this.setDnsPreset(dns.id);
            })
          }, (dns: DnsPreset) => dns.id)
        }
        .alignItems(HorizontalAlign.Start)
        .padding(16)
        .width('100%')
        .backgroundColor('#FFFFFF')
        .borderRadius(16)

        // Runtime logs card
        Column({ space: 8 }) {
          Row() {
            Text('运行日志')
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor('#111827')
            Blank()
            Text('刷新')
              .fontSize(12)
              .fontColor('#0F766E')
              .onClick(() => {
                this.pollStatus();
              })
          }
          .width('100%')

          if (!this.status.logs || this.status.logs.length === 0) {
            Text('暂无日志，启动连接后会显示握手与链路事件')
              .fontSize(12)
              .fontColor('#9CA3AF')
          } else {
            Column({ space: 4 }) {
              ForEach(this.status.logs.slice(-20).reverse(), (line: string, idx: number) => {
                Text(line)
                  .fontSize(11)
                  .fontColor('#374151')
                  .width('100%')
              }, (_line: string, idx: number) => `${idx}_${_line}`)
            }
            .width('100%')
            .padding(10)
            .backgroundColor('#F9FAFB')
            .borderRadius(10)
          }
        }
        .alignItems(HorizontalAlign.Start)
        .padding(16)
        .width('100%')
        .backgroundColor('#FFFFFF')
        .borderRadius(16)
      }
      .padding(16)
      .width('100%')
      .onClick(() => {
        this.hideKeyboard();
      })
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  private tabBarItem(idx: number, label: string) {
    Column({ space: 3 }) {
      Text(label)
        .fontSize(13)
        .fontWeight(this.currentTab === idx ? FontWeight.Bold : FontWeight.Normal)
        .fontColor(this.currentTab === idx ? '#0F766E' : '#6B7280')
      Row()
        .width(22)
        .height(3)
        .borderRadius(2)
        .backgroundColor(this.currentTab === idx ? '#0F766E' : Color.Transparent)
    }
    .justifyContent(FlexAlign.Center)
    .height(54)
    .layoutWeight(1)
    .onClick(() => {
      this.hideKeyboard();
      this.currentTab = idx;
    })
  }

  build() {
    Column() {
      if (this.status.running && this.configDirty) {
        Row({ space: 10 }) {
          Text('配置已修改，重连后生效')
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor('#92400E')
            .layoutWeight(1)
          Button(this.busy ? '重连中...' : '一键重连')
            .height(30)
            .fontSize(12)
            .fontColor('#FFFFFF')
            .backgroundColor('#D97706')
            .borderRadius(8)
            .enabled(!this.busy)
            .onClick(() => {
              this.reconnectVpn();
            })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 8, bottom: 8 })
        .backgroundColor('#FEF3C7')
      }

      Stack({ alignContent: Alignment.Top }) {
        Column() {
          if (this.currentTab === 0) {
            this.connectTab()
          } else if (this.currentTab === 1) {
            this.nodesTab()
          } else {
            this.settingsTab()
          }
        }
        .width('100%')
        .height('100%')

        if (this.toastMsg) {
          Text(this.toastMsg)
            .fontSize(13)
            .fontColor('#FFFFFF')
            .backgroundColor('#1F2937')
            .padding({ left: 14, right: 14, top: 8, bottom: 8 })
            .borderRadius(999)
            .margin({ top: 10 })
        }
      }
      .layoutWeight(1)
      .width('100%')

      // Bottom navigation bar
      Row() {
        this.tabBarItem(0, '连接')
        this.tabBarItem(1, '节点')
        this.tabBarItem(2, '分流与设置')
      }
      .width('100%')
      .backgroundColor('#FFFFFF')
      .border({ width: { top: 0.5 }, color: '#E5E7EB' })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#F4F6F5')
  }
}
