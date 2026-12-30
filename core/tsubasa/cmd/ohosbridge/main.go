// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

// Package main builds libtsubasa_core.so (C-ABI shared library) for HarmonyOS NEXT (arm64-v8a).
package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"bufio"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"net/http"
	"net/netip"
	"runtime/debug"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"

	"github.com/AFK-in-RL/tsubasa/crypto"
	"github.com/AFK-in-RL/tsubasa/netcfg"
	"github.com/AFK-in-RL/tsubasa/netstack"
	"github.com/AFK-in-RL/tsubasa/relay"
	"github.com/AFK-in-RL/tsubasa/subscribe"
	"github.com/AFK-in-RL/tsubasa/tun"
)

const (
	maxLogLines    = 80
	mobileMemLimit = 48 << 20 // 48 MiB -> triggers tsubasa memory.Short() modest buffers for mobile VPN
	defaultTunMTU  = 1400
)

func init() {
	// Keep Go heap within mobile VPN extension budget and enable modest gVisor TCP windows.
	if debug.SetMemoryLimit(-1) == math.MaxInt64 {
		debug.SetMemoryLimit(mobileMemLimit)
	}
}

type streamDialer struct {
	client atomic.Pointer[relay.Client]
}

func (d *streamDialer) DialContext(_ context.Context, network, addr string) (net.Conn, error) {
	c := d.client.Load()
	if c == nil {
		return nil, errors.New("stream client not ready")
	}
	switch network {
	case "tcp", "tcp4", "tcp6":
		return c.OpenStream(addr)
	default:
		return nil, errors.New("streams only handle tcp")
	}
}

type streamRouter struct {
	enabled bool
	client  atomic.Pointer[relay.Client]
	engine  atomic.Pointer[netstack.Engine]
}

func parseIPv4TCP(pkt []byte) (src, dst netip.AddrPort, flags byte, ok bool) {
	if len(pkt) < 20 || pkt[0]>>4 != 4 || pkt[9] != 6 {
		return netip.AddrPort{}, netip.AddrPort{}, 0, false
	}
	ihl := int(pkt[0]&0x0f) * 4
	if ihl < 20 || len(pkt) < ihl+14 {
		return netip.AddrPort{}, netip.AddrPort{}, 0, false
	}
	srcAddr := netip.AddrFrom4([4]byte(pkt[12:16]))
	dstAddr := netip.AddrFrom4([4]byte(pkt[16:20]))
	srcPort := binary.BigEndian.Uint16(pkt[ihl : ihl+2])
	dstPort := binary.BigEndian.Uint16(pkt[ihl+2 : ihl+4])
	return netip.AddrPortFrom(srcAddr, srcPort), netip.AddrPortFrom(dstAddr, dstPort), pkt[ihl+13], true
}

func (r *streamRouter) RouteOutbound(pkt []byte) bool {
	if !r.enabled {
		return true
	}
	eng := r.engine.Load()
	cli := r.client.Load()
	if eng == nil || cli == nil {
		return true
	}
	src, dst, flags, ok := parseIPv4TCP(pkt)
	if !ok {
		// UDP / ICMP / IPv6 stay on native FEC packet tunnel.
		return true
	}
	// Already terminated by gVisor netstack -> keep routing into streams.
	if eng.Has(src, dst) {
		eng.Inject(pkt)
		return false
	}
	// New TCP SYN when server supports streams -> terminate into Tsubasa stream.
	isSynOnly := (flags&0x02 != 0) && (flags&0x10 == 0)
	if isSynOnly && cli.StreamsAvailable() {
		eng.Inject(pkt)
		return false
	}
	return true
}

func (r *streamRouter) RouteInbound(_ []byte) bool {
	return true
}

type probeResult struct {
	OK       bool   `json:"ok"`
	GoogleOK bool   `json:"google_ok"`
	GoogleMs int64  `json:"google_ms"`
	ExitIP   string `json:"exit_ip"`
	TestedAt int64  `json:"tested_at"`
	Error    string `json:"error,omitempty"`
}

type activeSession struct {
	cancel         context.CancelFunc
	dev            *tun.Device
	client         *relay.Client
	engine         *netstack.Engine
	streamsEnabled bool
	nodeName       string
	server         string
	tunIP          string
	modeLabel      string
	startedAt      time.Time
	lastSample     time.Time
	lastUp         uint64
	lastDown       uint64
	upBps          float64
	downBps        float64
	lastErr        string
	lastProbe      *probeResult
}

var (
	mu      sync.Mutex
	current *activeSession
	logMu   sync.Mutex
	logRing []string
)

func appendLog(format string, args ...any) {
	ts := time.Now().Format("15:04:05")
	line := fmt.Sprintf("[%s] %s", ts, fmt.Sprintf(format, args...))
	logMu.Lock()
	logRing = append(logRing, line)
	if len(logRing) > maxLogLines {
		logRing = logRing[len(logRing)-maxLogLines:]
	}
	logMu.Unlock()
}

func getLogsCopy() []string {
	logMu.Lock()
	defer logMu.Unlock()
	out := make([]string, len(logRing))
	copy(out, logRing)
	return out
}

func jsonCString(v any) *C.char {
	b, err := json.Marshal(v)
	if err != nil {
		return C.CString(`{"ok":false,"error":"json marshal failed"}`)
	}
	return C.CString(string(b))
}

func resolveTunPrefix(nodeIP string) (netip.Prefix, string, int) {
	raw := strings.TrimSpace(nodeIP)
	if raw != "" {
		for _, part := range strings.Split(raw, ",") {
			part = strings.TrimSpace(part)
			if p, err := netip.ParsePrefix(part); err == nil && p.Addr().Is4() {
				addr := p.Addr()
				if p.Masked().Addr() == addr {
					addr = addr.Next().Next()
				}
				return netip.PrefixFrom(addr, p.Bits()), addr.String(), p.Bits()
			}
		}
	}
	def := netip.MustParsePrefix("10.9.0.2/24")
	return def, def.Addr().String(), def.Bits()
}

func describeWireMode(node subscribe.Node) string {
	if node.Look == "quic" {
		if node.SNI != "" {
			return fmt.Sprintf("QUIC (%s)", node.SNI)
		}
		return "QUIC"
	}
	if node.Obfs || node.ObfsPrefix != "" {
		pref := node.ObfsPrefix
		if pref == "" {
			pref = "tls"
		}
		return fmt.Sprintf("OBFS (%s)", pref)
	}
	return "UDP"
}

//export TsubasaParseLink
func TsubasaParseLink(uriC *C.char) *C.char {
	uri := C.GoString(uriC)
	node, err := subscribe.ParseURI(uri)
	if err != nil {
		return jsonCString(map[string]any{
			"ok":    false,
			"error": err.Error(),
		})
	}
	_, tunIP, tunPrefixLen := resolveTunPrefix(node.IP)
	name := node.Name
	if name == "" {
		name = node.Server
	}
	return jsonCString(map[string]any{
		"ok":             true,
		"name":           name,
		"server":         node.Server,
		"tun_ip":         tunIP,
		"tun_prefix_len": tunPrefixLen,
		"transport":      node.Transport,
		"look":           node.Look,
		"sni":            node.SNI,
		"obfs":           node.Obfs,
		"wire_mode":      describeWireMode(node),
	})
}

//export TsubasaStart
func TsubasaStart(tunFd C.int, uriC *C.char, enableStreams C.int) *C.char {
	uri := C.GoString(uriC)
	wantStreams := enableStreams != 0

	node, err := subscribe.ParseURI(uri)
	if err != nil {
		appendLog("解析链接失败: %v", err)
		return jsonCString(map[string]any{"ok": false, "error": err.Error()})
	}
	if node.Password == "" {
		appendLog("链接缺少密码")
		return jsonCString(map[string]any{"ok": false, "error": "missing password in tsubasa:// link"})
	}

	srvAddr, err := net.ResolveUDPAddr("udp", node.Server)
	if err != nil {
		appendLog("解析服务器地址失败 %s: %v", node.Server, err)
		return jsonCString(map[string]any{"ok": false, "error": fmt.Sprintf("resolve server: %v", err)})
	}

	dev, err := tun.FromFD(int(tunFd), "vpn-tun")
	if err != nil {
		appendLog("绑定 TUN fd=%d 失败: %v", int(tunFd), err)
		return jsonCString(map[string]any{"ok": false, "error": err.Error()})
	}

	tunPrefix, tunIP, _ := resolveTunPrefix(node.IP)
	modeText := "包模式"
	if wantStreams {
		modeText = "Streams 流模式"
	}
	appendLog("正在派生密钥并初始化 %s (%s, %s)", node.Server, describeWireMode(node), modeText)
	psk := crypto.DerivePSK(node.Password)

	var (
		router *streamRouter
		dialer *streamDialer
		engine *netstack.Engine
	)
	if wantStreams {
		dialer = &streamDialer{}
		var writeMu sync.Mutex
		eng, nerr := netstack.New(defaultTunMTU, dialer, func(pkt []byte) error {
			writeMu.Lock()
			_, werr := dev.Write(pkt)
			writeMu.Unlock()
			return werr
		})
		if nerr != nil {
			appendLog("netstack 初始化失败，自动回落包模式: %v", nerr)
			wantStreams = false
		} else {
			engine = eng
			router = &streamRouter{enabled: true}
			router.engine.Store(eng)
		}
	}

	// Non-root mobile sandbox uses UDP transport (raw socket Fake-TCP requires CAP_NET_RAW).
	cfg := relay.Config{
		PSK:       psk,
		MaxWire:   1452,
		Transport: "udp",
		Paths:     1,
		Calibrate: true,
		Measure:   true,
		Reorder:   true,
		BlockIPv6: true,
		Router:    router,
		FEC: relay.FECConfig{
			Enabled:        true,
			MaxGen:         16,
			ResidualTarget: 0.001,
			HARQ:           true,
		},
		Inner: []netip.Prefix{tunPrefix},
		OnSession: func(server string, streams bool) {
			if wantStreams && streams {
				appendLog("握手成功: %s (已启用 Streams 流模式)", server)
			} else if wantStreams && !streams {
				appendLog("握手成功: %s (服务端未开启 streams，回落包模式)", server)
			} else {
				appendLog("握手成功: %s (包模式, server streams=%v)", server, streams)
			}
		},
	}

	switch node.Look {
	case "quic":
		cfg.Look = "quic"
		cfg.LookName = node.SNI
		cfg.TwoKeys = (node.Hello == "browser")
	default:
		if node.Obfs || node.ObfsPrefix != "" {
			cfg.Obfs = true
			if node.ObfsPrefix != "" {
				cfg.ObfsPrefix = node.ObfsPrefix
			} else {
				cfg.ObfsPrefix = "tls"
			}
		}
	}

	if v4, _, err := netcfg.TunAddrs(tunPrefix.String()); err == nil && v4.IsValid() {
		cfg.Inner = []netip.Prefix{v4}
	}
	srvIP := srvAddr.AddrPort().Addr().Unmap()
	cfg.Servers = func(a netip.Addr) bool { return a.Unmap() == srvIP }

	if err := cfg.Validate(); err != nil {
		if engine != nil {
			engine.Close()
		}
		_ = dev.Close()
		appendLog("配置校验失败: %v", err)
		return jsonCString(map[string]any{"ok": false, "error": err.Error()})
	}

	mu.Lock()
	prev := current
	current = nil
	mu.Unlock()
	if prev != nil {
		prev.cancel()
		if prev.engine != nil {
			prev.engine.Close()
		}
		_ = prev.dev.Close()
	}

	ctx, cancel := context.WithCancel(context.Background())
	client := relay.NewTunClient(dev, []*net.UDPAddr{srvAddr}, cfg, 15*time.Second)
	if dialer != nil {
		dialer.client.Store(client)
	}
	if router != nil {
		router.client.Store(client)
	}
	if engine != nil {
		go engine.Run(ctx)
	}

	if err := client.Start(ctx); err != nil {
		cancel()
		if engine != nil {
			engine.Close()
		}
		_ = dev.Close()
		appendLog("隧道启动失败: %v", err)
		return jsonCString(map[string]any{"ok": false, "error": fmt.Sprintf("start tunnel: %v", err)})
	}

	name := node.Name
	if name == "" {
		name = node.Server
	}
	now := time.Now()
	mu.Lock()
	current = &activeSession{
		cancel:         cancel,
		dev:            dev,
		client:         client,
		engine:         engine,
		streamsEnabled: wantStreams && engine != nil,
		nodeName:       name,
		server:         node.Server,
		tunIP:          tunIP,
		modeLabel:      describeWireMode(node),
		startedAt:      now,
		lastSample:     now,
	}
	mu.Unlock()
	appendLog("隧道已启动: %s (TUN %s)", name, tunIP)

	return jsonCString(map[string]any{
		"ok":     true,
		"name":   name,
		"server": node.Server,
		"tun_ip": tunIP,
	})
}

//export TsubasaStop
func TsubasaStop() *C.char {
	mu.Lock()
	sess := current
	current = nil
	mu.Unlock()
	if sess != nil {
		appendLog("正在断开隧道: %s", sess.nodeName)
		sess.cancel()
		if sess.engine != nil {
			sess.engine.Close()
		}
		_ = sess.dev.Close()
	}
	return jsonCString(map[string]any{"ok": true})
}

//export TsubasaStatus
func TsubasaStatus() *C.char {
	mu.Lock()
	sess := current
	if sess == nil {
		mu.Unlock()
		return jsonCString(map[string]any{
			"running": false,
			"logs":    getLogsCopy(),
		})
	}
	st := sess.client.Stats()
	now := time.Now()
	dt := now.Sub(sess.lastSample).Seconds()
	if dt >= 0.4 {
		if st.BytesUp >= sess.lastUp {
			sess.upBps = float64(st.BytesUp-sess.lastUp) / dt
		}
		if st.BytesDown >= sess.lastDown {
			sess.downBps = float64(st.BytesDown-sess.lastDown) / dt
		}
		sess.lastUp = st.BytesUp
		sess.lastDown = st.BytesDown
		sess.lastSample = now
	}
	upBps := sess.upBps
	downBps := sess.downBps
	nodeName := sess.nodeName
	server := sess.server
	tunIP := sess.tunIP
	modeLabel := sess.modeLabel
	uptime := int64(now.Sub(sess.startedAt).Seconds())
	lastErr := sess.lastErr
	streamsEnabled := sess.streamsEnabled
	streamsAvail := sess.client.StreamsAvailable()
	streamsActive := streamsEnabled && sess.engine != nil && streamsAvail
	streamsOpen := sess.client.StreamsOpen()
	var streamsTcpTotal, streamsDialFail uint64
	if sess.engine != nil {
		es := sess.engine.Snapshot()
		streamsTcpTotal = es.TCP
		streamsDialFail = es.DialFail
	}
	var lastProbe *probeResult
	if sess.lastProbe != nil {
		cp := *sess.lastProbe
		lastProbe = &cp
	}
	mu.Unlock()

	lossPct := st.Loss * 100.0
	if math.IsNaN(lossPct) || math.IsInf(lossPct, 0) || lossPct < 0 {
		lossPct = 0
	}
	return jsonCString(map[string]any{
		"running":           true,
		"name":              nodeName,
		"server":            server,
		"tun_ip":            tunIP,
		"wire_mode":         modeLabel,
		"secured":           st.Secured,
		"streams_enabled":   streamsEnabled,
		"streams_active":    streamsActive,
		"streams_open":      streamsOpen,
		"streams_tcp_total": streamsTcpTotal,
		"streams_dial_fail": streamsDialFail,
		"uptime_sec":        uptime,
		"bytes_up":          st.BytesUp,
		"bytes_down":        st.BytesDown,
		"up_bps":            upBps,
		"down_bps":          downBps,
		"min_rtt_ms":        st.MinRTT.Milliseconds(),
		"last_rtt_ms":       st.LastRTT.Milliseconds(),
		"loss_pct":          lossPct,
		"delivered":         st.Delivered,
		"fec_recovered":     st.Recovered,
		"last_error":        lastErr,
		"probe":             lastProbe,
		"logs":              getLogsCopy(),
	})
}

func probeHTTPViaStream(c *relay.Client, hostPort, hostHeader, path string, timeout time.Duration) (int, string, int64, error) {
	start := time.Now()
	conn, err := c.OpenStream(hostPort)
	if err != nil {
		return 0, "", 0, err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(timeout))
	reqStr := fmt.Sprintf("GET %s HTTP/1.1\r\nHost: %s\r\nUser-Agent: Yamabiko-OHOS/0.4\r\nConnection: close\r\n\r\n", path, hostHeader)
	if _, err := io.WriteString(conn, reqStr); err != nil {
		return 0, "", 0, err
	}
	resp, err := http.ReadResponse(bufio.NewReader(conn), nil)
	if err != nil {
		return 0, "", 0, err
	}
	defer resp.Body.Close()
	bodyBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 256))
	ms := time.Since(start).Milliseconds()
	return resp.StatusCode, strings.TrimSpace(string(bodyBytes)), ms, nil
}

//export TsubasaProbe
func TsubasaProbe() *C.char {
	mu.Lock()
	sess := current
	mu.Unlock()
	if sess == nil {
		return jsonCString(probeResult{OK: false, Error: "隧道未启动"})
	}
	if !sess.client.StreamsAvailable() {
		res := probeResult{
			OK:       false,
			TestedAt: time.Now().UnixMilli(),
			Error:    "服务端未启用 Streams，无法直测 HTTP",
		}
		mu.Lock()
		if current == sess {
			sess.lastProbe = &res
		}
		mu.Unlock()
		return jsonCString(res)
	}

	res := probeResult{TestedAt: time.Now().UnixMilli()}
	code, _, ms, gerr := probeHTTPViaStream(sess.client, "www.gstatic.com:80", "www.gstatic.com", "/generate_204", 6*time.Second)
	if gerr == nil && (code == 204 || code == 200) {
		res.GoogleOK = true
		res.GoogleMs = ms
	} else if gerr != nil {
		res.Error = fmt.Sprintf("Google 探测失败: %v", gerr)
	} else {
		res.Error = fmt.Sprintf("Google 返回 HTTP %d", code)
	}

	ipCode, ipBody, _, ierr := probeHTTPViaStream(sess.client, "api.ipify.org:80", "api.ipify.org", "/", 6*time.Second)
	if ierr == nil && ipCode == 200 && len(ipBody) > 0 && len(ipBody) <= 64 {
		res.ExitIP = ipBody
	}

	res.OK = res.GoogleOK
	if res.GoogleOK {
		appendLog("连通性探测成功: Google %dms, 出口 IP=%s", res.GoogleMs, res.ExitIP)
	} else {
		appendLog("连通性探测异常: %s", res.Error)
	}

	mu.Lock()
	if current == sess {
		sess.lastProbe = &res
	}
	mu.Unlock()
	return jsonCString(res)
}

//export TsubasaFree
func TsubasaFree(p *C.char) {
	if p != nil {
		C.free(unsafe.Pointer(p))
	}
}

func main() {}
