export interface AppPreset {
  name: string;
  bundleName: string;
  defaultBypass: boolean;
}

export const CN_APP_PRESETS: Array<AppPreset> = [
  // 核心社交与办公
  { name: '微信', bundleName: 'com.tencent.wechat', defaultBypass: true },
  { name: 'QQ', bundleName: 'com.tencent.mqq', defaultBypass: true },
  { name: '企业微信', bundleName: 'com.tencent.wework.hmos', defaultBypass: true },
  { name: '飞书', bundleName: 'com.ss.feishu.hmos', defaultBypass: true },
  { name: '钉钉', bundleName: 'com.dingtalk.hmos', defaultBypass: true },
  // 支付与银行
  { name: '支付宝', bundleName: 'com.alipay.mobile.client', defaultBypass: true },
  { name: '云闪付', bundleName: 'com.unionpay.hmoswallet', defaultBypass: true },
  { name: '华为钱包', bundleName: 'com.huawei.hmsapp.wallet', defaultBypass: true },
  { name: '招商银行', bundleName: 'com.cmbchina.harmony', defaultBypass: true },
  { name: '工商银行', bundleName: 'com.icbc.harmonyclient', defaultBypass: true },
  { name: '建设银行', bundleName: 'com.ccb.harmonyos', defaultBypass: true },
  { name: '中国银行', bundleName: 'com.boc.hmos.bocmbci', defaultBypass: true },
  // 电商与生活
  { name: '淘宝', bundleName: 'com.taobao.taobao4hmos', defaultBypass: true },
  { name: '京东', bundleName: 'com.jd.hm.mall', defaultBypass: true },
  { name: '拼多多', bundleName: 'com.xunmeng.pinduoduo', defaultBypass: true },
  { name: '闲鱼', bundleName: 'com.taobao.idlefish4ohos', defaultBypass: true },
  { name: '美团', bundleName: 'com.sankuai.hmeituan', defaultBypass: true },
  // 出行与地图
  { name: '高德地图', bundleName: 'com.amap.hmapp', defaultBypass: true },
  { name: '百度地图', bundleName: 'com.baidu.hmmap', defaultBypass: true },
  { name: '滴滴出行', bundleName: 'com.sdu.didi.hmos.psnger', defaultBypass: true },
  { name: '铁路12306', bundleName: 'com.chinarailway.ticketingHM', defaultBypass: true },
  { name: '携程旅行', bundleName: 'com.ctrip.harmonynext', defaultBypass: true },
  { name: '交管12123', bundleName: 'com.tmri.app.hm', defaultBypass: true },
  // 影音与社区
  { name: '抖音', bundleName: 'com.ss.hm.ugc.aweme', defaultBypass: true },
  { name: '小红书', bundleName: 'com.xingin.xhs_hos', defaultBypass: true },
  { name: '哔哩哔哩', bundleName: 'yylx.danmaku.bili', defaultBypass: true },
  { name: '微博', bundleName: 'com.sina.weibo.stage', defaultBypass: false },
  { name: '知乎', bundleName: 'com.zhihu.hmos', defaultBypass: false },
  { name: '腾讯视频', bundleName: 'com.tencent.videohm', defaultBypass: true },
  { name: '爱奇艺', bundleName: 'com.qiyi.video.hmos', defaultBypass: true },
  { name: '网易云音乐', bundleName: 'com.netease.cloudmusic.hm', defaultBypass: true },
  { name: 'QQ音乐', bundleName: 'com.tencent.hm.qqmusic', defaultBypass: true },
  { name: '华为应用市场', bundleName: 'com.huawei.hmsapp.appgallery', defaultBypass: true }
];

export interface DnsPreset {
  id: string;
  label: string;
  servers: Array<string>;
}

export const DNS_PRESETS: Array<DnsPreset> = [
  { id: 'cf_google', label: 'Cloudflare + Google (1.1.1.1 / 8.8.8.8)', servers: ['1.1.1.1', '8.8.8.8'] },
  { id: 'ali_cf', label: '阿里 + Cloudflare (223.5.5.5 / 1.1.1.1)', servers: ['223.5.5.5', '1.1.1.1'] },
  { id: 'cf_only', label: '仅 Cloudflare (1.1.1.1 / 1.0.0.1)', servers: ['1.1.1.1', '1.0.0.1'] }
];

export function defaultBypassBundles(): Array<string> {
  return CN_APP_PRESETS.filter((p: AppPreset) => p.defaultBypass).map((p: AppPreset) => p.bundleName);
}

export function resolveDnsServers(dnsId: string): Array<string> {
  for (let i = 0; i < DNS_PRESETS.length; i++) {
    if (DNS_PRESETS[i].id === dnsId) {
      return DNS_PRESETS[i].servers;
    }
  }
  return DNS_PRESETS[0].servers;
}

export function parseBundleListText(text: string): Array<string> {
  const parts = text.split(/[\n,;]+/);
  const out: Array<string> = [];
  for (let i = 0; i < parts.length; i++) {
    const cleaned = parts[i].trim();
    if (cleaned.length > 0 && out.indexOf(cleaned) === -1) {
      out.push(cleaned);
    }
  }
  return out;
}
