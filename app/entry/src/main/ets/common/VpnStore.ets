import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { defaultBypassBundles } from './AppRules';

const FILE_CONFIG = 'yamabiko_config.json';
const FILE_STATUS = 'vpn_status.json';
const FILE_PROBE_REQ = 'probe_req.txt';
const LEGACY_FILE_URI = 'node_uri.txt';

export type RouteMode = 'bypass_cn' | 'proxy_only' | 'global';

export interface NodeItem {
  id: string;
  name: string;
  uri: string;
  server: string;
  wireMode: string;
  tunIp: string;
  tunPrefixLen: number;
}

export interface AppConfig {
  nodes: Array<NodeItem>;
  activeNodeId: string;
  routeMode: RouteMode;
  bypassApps: Array<string>;
  customBypassText: string;
  proxyOnlyText: string;
  dnsPreset: string;
  enableStreams: boolean;
}

export interface ParsedLink {
  ok: boolean;
  name?: string;
  server?: string;
  tun_ip?: string;
  tun_prefix_len?: number;
  transport?: string;
  look?: string;
  sni?: string;
  obfs?: boolean;
  wire_mode?: string;
  error?: string;
}

export interface ProbeResult {
  ok: boolean;
  google_ok?: boolean;
  google_ms?: number;
  exit_ip?: string;
  tested_at?: number;
  error?: string;
}

export interface TunnelStatus {
  running: boolean;
  name?: string;
  server?: string;
  tun_ip?: string;
  wire_mode?: string;
  secured?: boolean;
  streams_enabled?: boolean;
  streams_active?: boolean;
  streams_open?: number;
  streams_tcp_total?: number;
  streams_dial_fail?: number;
  uptime_sec?: number;
  bytes_up?: number;
  bytes_down?: number;
  up_bps?: number;
  down_bps?: number;
  min_rtt_ms?: number;
  last_rtt_ms?: number;
  loss_pct?: number;
  delivered?: number;
  fec_recovered?: number;
  last_error?: string;
  probe?: ProbeResult;
  logs?: Array<string>;
  updated_at_ms?: number;
}

export interface StartResult {
  ok: boolean;
  name?: string;
  server?: string;
  tun_ip?: string;
  error?: string;
}

function sharedDir(context: common.Context): string {
  try {
    return context.getApplicationContext().filesDir;
  } catch (_e) {
    return context.filesDir;
  }
}

function writeTextAtomic(dir: string, filename: string, content: string): void {
  const target = `${dir}/${filename}`;
  const tmp = `${target}.tmp`;
  const file = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(file.fd, content);
  } finally {
    fs.closeSync(file);
  }
  fs.renameSync(tmp, target);
}

function readTextSafe(dir: string, filename: string): string {
  const target = `${dir}/${filename}`;
  try {
    if (!fs.accessSync(target)) {
      return '';
    }
    return fs.readTextSync(target);
  } catch (_e) {
    return '';
  }
}

export function createDefaultConfig(): AppConfig {
  return {
    nodes: [],
    activeNodeId: '',
    routeMode: 'bypass_cn',
    bypassApps: defaultBypassBundles(),
    customBypassText: '',
    proxyOnlyText: 'com.huawei.hmos.browser',
    dnsPreset: 'cf_google',
    enableStreams: true
  };
}

export function loadAppConfig(context: common.Context): AppConfig {
  const dir = sharedDir(context);
  const raw = readTextSafe(dir, FILE_CONFIG).trim();
  if (raw) {
    try {
      const parsed = JSON.parse(raw) as AppConfig;
      const def = createDefaultConfig();
      return {
        nodes: Array.isArray(parsed.nodes) ? parsed.nodes : def.nodes,
        activeNodeId: typeof parsed.activeNodeId === 'string' ? parsed.activeNodeId : '',
        routeMode: (parsed.routeMode === 'bypass_cn' || parsed.routeMode === 'proxy_only' || parsed.routeMode === 'global')
          ? parsed.routeMode
          : def.routeMode,
        bypassApps: Array.isArray(parsed.bypassApps) ? parsed.bypassApps : def.bypassApps,
        customBypassText: typeof parsed.customBypassText === 'string' ? parsed.customBypassText : '',
        proxyOnlyText: typeof parsed.proxyOnlyText === 'string' ? parsed.proxyOnlyText : def.proxyOnlyText,
        dnsPreset: typeof parsed.dnsPreset === 'string' ? parsed.dnsPreset : def.dnsPreset,
        enableStreams: typeof parsed.enableStreams === 'boolean' ? parsed.enableStreams : def.enableStreams
      };
    } catch (_e) {
      // fall through
    }
  }

  // Migrate single legacy node_uri.txt if present
  const def = createDefaultConfig();
  const legacyUri = readTextSafe(dir, LEGACY_FILE_URI).trim();
  if (legacyUri.startsWith('tsubasa://')) {
    const item: NodeItem = {
      id: `node_${Date.now()}`,
      name: '默认节点',
      uri: legacyUri,
      server: '',
      wireMode: 'UDP',
      tunIp: '10.9.0.2',
      tunPrefixLen: 24
    };
    def.nodes = [item];
    def.activeNodeId = item.id;
  }
  return def;
}

export function saveAppConfig(context: common.Context, cfg: AppConfig): void {
  writeTextAtomic(sharedDir(context), FILE_CONFIG, JSON.stringify(cfg));
}

export function getActiveNode(cfg: AppConfig): NodeItem | null {
  if (cfg.nodes.length === 0) {
    return null;
  }
  for (let i = 0; i < cfg.nodes.length; i++) {
    if (cfg.nodes[i].id === cfg.activeNodeId) {
      return cfg.nodes[i];
    }
  }
  return cfg.nodes[0];
}

export function writeStatusSnapshot(context: common.Context, status: TunnelStatus): void {
  status.updated_at_ms = Date.now();
  writeTextAtomic(sharedDir(context), FILE_STATUS, JSON.stringify(status));
}

export function writeStatusError(context: common.Context, msg: string): void {
  writeStatusSnapshot(context, {
    running: false,
    last_error: msg
  });
}

export function readStatusSnapshot(context: common.Context): TunnelStatus {
  const raw = readTextSafe(sharedDir(context), FILE_STATUS).trim();
  if (!raw) {
    return { running: false };
  }
  try {
    const st = JSON.parse(raw) as TunnelStatus;
    if (st.running && st.updated_at_ms && (Date.now() - st.updated_at_ms) > 6000) {
      return { running: false, last_error: st.last_error, logs: st.logs };
    }
    return st;
  } catch (_e) {
    return { running: false };
  }
}

export function requestTunnelProbe(context: common.Context): number {
  const token = Date.now();
  writeTextAtomic(sharedDir(context), FILE_PROBE_REQ, `${token}`);
  return token;
}

export function readProbeRequestToken(context: common.Context): number {
  const raw = readTextSafe(sharedDir(context), FILE_PROBE_REQ).trim();
  if (!raw) {
    return 0;
  }
  const parsed = Number(raw);
  return Number.isFinite(parsed) ? parsed : 0;
}

export function formatBytes(bytes: number): string {
  if (!bytes || bytes <= 0) {
    return '0 B';
  }
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  let idx = 0;
  let val = bytes;
  while (val >= 1024 && idx < units.length - 1) {
    val /= 1024;
    idx++;
  }
  return `${val.toFixed(idx === 0 ? 0 : 2)} ${units[idx]}`;
}

export function formatSpeed(bps: number): string {
  if (!bps || bps <= 0) {
    return '0 B/s';
  }
  return `${formatBytes(bps)}/s`;
}

export function formatUptime(sec: number): string {
  if (!sec || sec < 0) {
    return '00:00';
  }
  const h = Math.floor(sec / 3600);
  const m = Math.floor((sec % 3600) / 60);
  const s = sec % 60;
  const pad = (n: number): string => (n < 10 ? `0${n}` : `${n}`);
  return h > 0 ? `${pad(h)}:${pad(m)}:${pad(s)}` : `${pad(m)}:${pad(s)}`;
}
