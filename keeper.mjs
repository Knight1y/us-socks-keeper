// Auto-failover front-hop keeper & proxy manager for Clash Verge Rev (Mihomo)
// Portable across airports, profiles, and Windows machines — zero personal defaults.
// Reads config.json dynamically on every tick. Does NOT modify Script.js or routing rules.
// Never accepts or logs credentials via CLI arguments or log files (--add-proxy reads JSON from stdin).

import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const LOG_FILE = path.join(__dirname, 'keeper.log');
const PID_FILE = path.join(__dirname, 'keeper.pid');
const CFG_FILE = path.join(__dirname, 'config.json');

const CHECK_URL = 'https://www.gstatic.com/generate_204';

const COMMON_EXIT_GROUPS = [
  '🚀节点选择',
  '节点选择',
  '手动切换',
  '节点列表',
  '默认代理',
  '国外流量',
  'PROXY',
  'Proxy',
  'Proxies'
];

const INFO_NODE_RE = /(剩余流量|距离下次|套餐到期|过期时间|官网|网址|地址|重置|电报|\bTG\b|群组|频道|通知|客服|失联|防走丢|流量已用)/i;

const FRONT_PATTERNS = {
  JP: /(🇯🇵|日本|\bJP\b|Japan|Tokyo|Osaka|东京|大阪)/i,
  SG: /(🇸🇬|新加坡|狮城|\bSG\b|Singapore)/i,
  US: /(🇺🇸|美国|\bUS\b|United States|Los Angeles|Seattle|San Jose|New York|洛杉矶|硅谷|圣何塞|西雅图|纽约)/i,
  HK: /(🇭🇰|香港|\bHK\b|Hong Kong)/i,
  TW: /(🇹🇼|台湾|\bTW\b|Taiwan|Taipei|台北)/i,
  ALL: /.+/
};

const GROUP_TYPES = new Set([
  'Selector', 'URLTest', 'Fallback', 'LoadBalance', 'Relay',
  'Direct', 'Reject', 'RejectDrop', 'Compatible', 'Pass'
]);

const args = process.argv.slice(2);
const hasFlag = (f) => args.includes(f);
const getOpt = (f, fallback) => {
  const i = args.indexOf(f);
  return i >= 0 && args[i + 1] ? args[i + 1] : fallback;
};

const INTERVAL_SEC = Math.max(10, Number(getOpt('--interval', '30')) || 30);
const FAIL_THRESHOLD = Math.max(1, Number(getOpt('--fails', '2')) || 2);
const TIMEOUT_MS = Math.max(1500, Number(getOpt('--timeout', '3500')) || 3500);
const ONCE = hasFlag('--once');
const STATUS_ONLY = hasFlag('--status');
const LIST_NODES = hasFlag('--list-nodes');
const DRY_RUN = hasFlag('--dry-run');
const FORCE_FASTEST = hasFlag('--force-fastest');
const APPLY_CONFIG = hasFlag('--apply-config');
const ADD_PROXY = hasFlag('--add-proxy');
const DELETE_PROXY = hasFlag('--delete-proxy');
const SWITCH_TO = getOpt('--switch-to', '');

function loadConfig() {
  try {
    if (!fs.existsSync(CFG_FILE)) {
      return { exitNode: '', exitGroup: '', frontRegion: 'JP', clashDir: '' };
    }
    const raw = fs.readFileSync(CFG_FILE, 'utf8').replace(/^\uFEFF/, '');
    const j = JSON.parse(raw);
    return {
      exitNode: typeof j.exitNode === 'string' ? j.exitNode.trim() : '',
      exitGroup: typeof j.exitGroup === 'string' ? j.exitGroup.trim() : '',
      frontRegion: typeof j.frontRegion === 'string' && FRONT_PATTERNS[j.frontRegion] ? j.frontRegion : 'JP',
      clashDir: typeof j.clashDir === 'string' ? j.clashDir.trim() : ''
    };
  } catch {
    return { exitNode: '', exitGroup: '', frontRegion: 'JP', clashDir: '' };
  }
}

function saveConfig(cfg) {
  const out = {
    exitNode: cfg.exitNode || '',
    exitGroup: cfg.exitGroup || '',
    frontRegion: FRONT_PATTERNS[cfg.frontRegion] ? cfg.frontRegion : 'JP'
  };
  if (cfg.clashDir) out.clashDir = cfg.clashDir;
  fs.writeFileSync(CFG_FILE, JSON.stringify(out, null, 2) + '\n', 'utf8');
}

function findClashDir(cfg) {
  const appData = process.env.APPDATA || '';
  const home = process.env.USERPROFILE || '';
  const candidates = [
    cfg?.clashDir,
    appData ? path.join(appData, 'io.github.clash-verge-rev.clash-verge-rev') : '',
    appData ? path.join(appData, 'io.github.clash-verge.clash-verge') : '',
    home ? path.join(home, '.config', 'clash-verge-rev') : ''
  ].filter(Boolean);

  for (const dir of candidates) {
    if (fs.existsSync(path.join(dir, 'clash-verge.yaml')) || fs.existsSync(path.join(dir, 'profiles.yaml'))) {
      return dir;
    }
  }
  return candidates[0] || '';
}

function log(msg) {
  const ts = new Date().toLocaleString('sv-SE', { hour12: false });
  const line = `[${ts}] ${msg}`;
  console.log(line);
  try {
    if (fs.existsSync(LOG_FILE) && fs.statSync(LOG_FILE).size > 512 * 1024) {
      fs.writeFileSync(LOG_FILE, line + '\n', 'utf8');
    } else {
      fs.appendFileSync(LOG_FILE, line + '\n', 'utf8');
    }
  } catch {
    // ignore log write errors
  }
}

function readYamlScalar(text, key) {
  const re = new RegExp(`^${escapeRegExp(key)}:\\s*([^\\r\\n#]+)`, 'm');
  const m = text.match(re);
  if (!m) return '';
  let val = m[1].trim();
  if ((val.startsWith("'") && val.endsWith("'")) || (val.startsWith('"') && val.endsWith('"'))) {
    val = val.slice(1, -1);
  }
  return val.trim();
}

function findMihomoEndpoint(clashDir) {
  // 1) Preferred: Clash Verge Rev named pipe
  try {
    const pipes = fs.readdirSync('\\\\.\\pipe\\');
    const prod = pipes.find((n) => n.startsWith('verge-mihomo-production-'));
    const any = prod || pipes.find((n) => n.startsWith('verge-mihomo-') || n.startsWith('mihomo-'));
    if (any) {
      return { kind: 'pipe', socketPath: '\\\\.\\pipe\\' + any, secret: '' };
    }
  } catch {
    // ignore pipe enumeration errors
  }

  // 2) Fallback: HTTP external-controller from clash-verge.yaml / config.yaml
  for (const fname of ['clash-verge.yaml', 'config.yaml']) {
    const fp = clashDir ? path.join(clashDir, fname) : '';
    if (!fp || !fs.existsSync(fp)) continue;
    try {
      const txt = fs.readFileSync(fp, 'utf8');
      const ctrl = readYamlScalar(txt, 'external-controller');
      if (!ctrl) continue;
      const secret = readYamlScalar(txt, 'secret');
      let host = '127.0.0.1';
      let port = 9090;
      const m = ctrl.match(/^(?:https?:\/\/)?([^:\s]+):(\d+)$/);
      if (m) {
        host = m[1] === '0.0.0.0' || m[1] === '' ? '127.0.0.1' : m[1];
        port = Number(m[2]);
      } else if (/^:\d+$/.test(ctrl)) {
        port = Number(ctrl.slice(1));
      }
      if (port > 0) return { kind: 'http', host, port, secret };
    } catch {
      // ignore
    }
  }

  throw new Error('未找到运行中的 Mihomo 管道或控制端口（请确认 Clash Verge 已启动）');
}

function api(ep, method, reqPath, payload, timeoutMs = 8000) {
  return new Promise((resolve, reject) => {
    const body = payload ? JSON.stringify(payload) : null;
    const headers = {};
    if (body) {
      headers['Content-Type'] = 'application/json';
      headers['Content-Length'] = Buffer.byteLength(body);
    }
    if (ep.secret) {
      headers['Authorization'] = `Bearer ${ep.secret}`;
    }
    const opts =
      ep.kind === 'pipe'
        ? { socketPath: ep.socketPath, method, path: reqPath, timeout: timeoutMs, headers }
        : { host: ep.host, port: ep.port, method, path: reqPath, timeout: timeoutMs, headers };

    const req = http.request(opts, (res) => {
      let data = '';
      res.on('data', (c) => (data += c));
      res.on('end', () => {
        let json = null;
        try {
          json = data ? JSON.parse(data) : null;
        } catch {
          // plain text
        }
        resolve({ status: res.statusCode || 0, text: data, json });
      });
    });
    req.on('timeout', () => req.destroy(new Error(`API timeout: ${method} ${reqPath}`)));
    req.on('error', reject);
    if (body) req.write(body);
    req.end();
  });
}

async function probeDelay(ep, proxyName, timeoutMs = TIMEOUT_MS) {
  try {
    const r = await api(
      ep,
      'GET',
      `/proxies/${encodeURIComponent(proxyName)}/delay?timeout=${timeoutMs}&url=${encodeURIComponent(CHECK_URL)}`,
      null,
      timeoutMs + 2500
    );
    if (r.status === 200 && r.json && typeof r.json.delay === 'number' && r.json.delay > 0) {
      return r.json.delay;
    }
    return null;
  } catch {
    return null;
  }
}

function escapeRegExp(s) {
  return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function yamlSingleQuote(s) {
  return `'${String(s).replace(/'/g, "''")}'`;
}

function yamlSmartQuote(s) {
  const str = String(s);
  if (str === '' || /[:#\[\]{},&*!|>'"%@`]|^\s|\s$/.test(str)) {
    return yamlSingleQuote(str);
  }
  return str;
}

function unquoteYaml(s) {
  const t = String(s || '').trim();
  if (t.length >= 2 && t.startsWith("'") && t.endsWith("'")) {
    return t.slice(1, -1).replace(/''/g, "'");
  }
  if (t.length >= 2 && t.startsWith('"') && t.endsWith('"')) {
    try {
      return JSON.parse(t);
    } catch {
      return t.slice(1, -1);
    }
  }
  return t;
}

function isChainableExit(proxyObj) {
  if (!proxyObj) return false;
  const t = String(proxyObj.type || '').toLowerCase();
  return t === 'socks5' || t === 'http' || Boolean(proxyObj['dialer-proxy']);
}

function detectExitGroup(proxiesMap, preferredGroup) {
  if (preferredGroup && proxiesMap[preferredGroup]?.type === 'Selector') {
    return preferredGroup;
  }
  for (const name of COMMON_EXIT_GROUPS) {
    if (proxiesMap[name]?.type === 'Selector') return name;
  }
  const selectors = Object.entries(proxiesMap)
    .filter(([name, p]) => name !== 'GLOBAL' && p?.type === 'Selector' && Array.isArray(p.all))
    .sort((a, b) => b[1].all.length - a[1].all.length);
  if (selectors.length > 0) return selectors[0][0];
  if (proxiesMap.GLOBAL?.type === 'Selector') return 'GLOBAL';
  throw new Error('未找到可用的 Selector 策略组');
}

function resolveTargetExit(proxiesMap, exitGroup, cfgExit) {
  if (cfgExit && proxiesMap[cfgExit]) return cfgExit;
  const groupAll = proxiesMap[exitGroup]?.all || [];
  const candidates = groupAll.filter((n) => proxiesMap[n] && !GROUP_TYPES.has(proxiesMap[n].type));
  const chainable = candidates.find((n) => isChainableExit(proxiesMap[n]));
  if (chainable) return chainable;
  const real = candidates.find((n) => !INFO_NODE_RE.test(n));
  if (real) return real;
  if (candidates.length > 0) return candidates[0];
  return cfgExit || '';
}

function getFrontCandidates(proxiesMap, targetExit, frontRegion) {
  const re = FRONT_PATTERNS[frontRegion] || FRONT_PATTERNS.JP;
  return Object.keys(proxiesMap)
    .filter((n) => {
      if (n === targetExit) return false;
      const p = proxiesMap[n];
      if (!p || GROUP_TYPES.has(p.type)) return false;
      if (isChainableExit(p)) return false;
      if (INFO_NODE_RE.test(n)) return false;
      return re.test(n);
    })
    .sort();
}

function preserveTunState(rawYaml, liveTun) {
  let out = rawYaml;
  if (liveTun && typeof liveTun.enable === 'boolean') {
    out = out.replace(/(\r?\ntun:[\s\S]*?\r?\n  enable:\s*)(true|false)/, `$1${liveTun.enable}`);
    if (liveTun.stack) {
      const stackLower = String(liveTun.stack).toLowerCase();
      out = out.replace(/(\r?\ntun:[\s\S]*?\r?\n  stack:\s*)[^\r\n]+/, `$1${stackLower}`);
    }
  }
  return out;
}

function patchYamlForDialerAndTun(rawYaml, targetNode, targetFront, liveTun) {
  const eol = rawYaml.includes('\r\n') ? '\r\n' : '\n';
  let out = rawYaml;

  const lines = out.split(/\r?\n/);
  let inProxies = false;
  let itemStart = -1;
  let itemIndent = '';
  let fieldIndent = '  ';

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (!inProxies) {
      if (/^proxies:\s*$/.test(line)) inProxies = true;
      continue;
    }
    if (/^\S/.test(line) && !/^-\s/.test(line)) break;
    const m = line.match(/^(\s*)-\s+(.*)$/);
    if (m) {
      const curIndent = m[1];
      const inline = m[2].trim();
      const inlineName = inline.match(/^name:\s*(.+)$/);
      if (inlineName && unquoteYaml(inlineName[1]) === targetNode) {
        itemStart = i;
        itemIndent = curIndent;
        fieldIndent = curIndent + '  ';
        break;
      }
      // Also support items where first key is not `name:` (e.g. `- type: 'socks5'` or sorted alphabetically)
      let j = i + 1;
      let matched = false;
      while (j < lines.length) {
        const sub = lines[j];
        if (new RegExp(`^${escapeRegExp(curIndent)}-\\s`).test(sub) || (/^\S/.test(sub) && !/^-\s/.test(sub))) break;
        const nm = sub.match(new RegExp(`^${escapeRegExp(curIndent)}\\s+name:\\s*(.+)$`));
        if (nm && unquoteYaml(nm[1]) === targetNode) {
          matched = true;
          break;
        }
        j++;
      }
      if (matched) {
        itemStart = i;
        itemIndent = curIndent;
        fieldIndent = curIndent + '  ';
        break;
      }
    }
  }

  if (itemStart < 0) {
    throw new Error(`clash-verge.yaml 中找不到节点「${targetNode}」`);
  }

  let itemEnd = lines.length;
  for (let i = itemStart + 1; i < lines.length; i++) {
    const line = lines[i];
    if (new RegExp(`^${escapeRegExp(itemIndent)}-\\s`).test(line)) {
      itemEnd = i;
      break;
    }
    if (/^\S/.test(line) && !/^-\s/.test(line)) {
      itemEnd = i;
      break;
    }
  }

  const dialerRe = new RegExp(`^${escapeRegExp(fieldIndent)}dialer-proxy:\\s*`);
  const typeRe = new RegExp(`^${escapeRegExp(fieldIndent)}type:\\s*`);
  const safeFront = yamlSmartQuote(targetFront);

  let foundDialer = false;
  for (let i = itemStart + 1; i < itemEnd; i++) {
    if (dialerRe.test(lines[i])) {
      lines[i] = `${fieldIndent}dialer-proxy: ${safeFront}`;
      foundDialer = true;
      break;
    }
  }
  if (!foundDialer) {
    let inserted = false;
    for (let i = itemStart + 1; i < itemEnd; i++) {
      if (typeRe.test(lines[i])) {
        lines.splice(i + 1, 0, `${fieldIndent}dialer-proxy: ${safeFront}`);
        inserted = true;
        break;
      }
    }
    if (!inserted) {
      lines.splice(itemEnd, 0, `${fieldIndent}dialer-proxy: ${safeFront}`);
    }
  }

  out = lines.join(eol);
  return preserveTunState(out, liveTun);
}

// Find active profile's Clash Verge `proxies` enhancement YAML file (prepend/append/delete)
function findActiveProxiesEnhanceFile(clashDir) {
  const profilesYaml = path.join(clashDir, 'profiles.yaml');
  if (!fs.existsSync(profilesYaml)) return null;
  const text = fs.readFileSync(profilesYaml, 'utf8');
  const lines = text.split(/\r?\n/);

  let currentUid = '';
  const items = [];
  let cur = null;
  let inOption = false;

  for (const line of lines) {
    if (!cur && /^current:\s*(.+)/.test(line)) {
      currentUid = unquoteYaml(line.replace(/^current:\s*/, ''));
      continue;
    }
    if (/^-\s*uid:\s*(.+)/.test(line)) {
      if (cur) items.push(cur);
      cur = { uid: unquoteYaml(line.replace(/^-\s*uid:\s*/, '')), type: '', file: '', optionProxies: '' };
      inOption = false;
      continue;
    }
    if (!cur) continue;
    if (/^\s{2}option:\s*$/.test(line)) {
      inOption = true;
      continue;
    }
    if (/^\s{2}\S/.test(line)) {
      inOption = false;
    }
    if (!inOption) {
      const tm = line.match(/^\s{2}type:\s*(.+)/);
      if (tm) cur.type = unquoteYaml(tm[1]);
      const fm = line.match(/^\s{2}file:\s*(.+)/);
      if (fm) cur.file = unquoteYaml(fm[1]);
    } else {
      const pm = line.match(/^\s{4}proxies:\s*(.+)/);
      if (pm) cur.optionProxies = unquoteYaml(pm[1]);
    }
  }
  if (cur) items.push(cur);

  if (!currentUid) return null;
  const active = items.find((it) => it.uid === currentUid);
  if (!active || !active.optionProxies) return null;
  const pxItem = items.find((it) => it.uid === active.optionProxies && it.type === 'proxies');
  if (!pxItem || !pxItem.file) return null;
  return path.join(clashDir, 'profiles', pxItem.file);
}

function buildProxyYamlEntry(proxyObj, itemIndent, fieldIndent, eol, dialerProxy = '') {
  const lines = [];
  lines.push(`${itemIndent}- type: ${yamlSingleQuote(proxyObj.type)}`);
  lines.push(`${fieldIndent}name: ${yamlSingleQuote(proxyObj.name)}`);
  lines.push(`${fieldIndent}server: ${yamlSingleQuote(proxyObj.server)}`);
  lines.push(`${fieldIndent}port: ${Number(proxyObj.port)}`);
  if (proxyObj.username) lines.push(`${fieldIndent}username: ${yamlSingleQuote(proxyObj.username)}`);
  if (proxyObj.password) lines.push(`${fieldIndent}password: ${yamlSingleQuote(proxyObj.password)}`);
  if (proxyObj.udp) lines.push(`${fieldIndent}udp: true`);
  if (dialerProxy) lines.push(`${fieldIndent}dialer-proxy: ${yamlSingleQuote(dialerProxy)}`);
  return lines.join(eol);
}

function yamlHasProxyName(rawYaml, name) {
  const re = /^\s*(?:-\s*)?name:\s*(.+)$/gm;
  let m;
  while ((m = re.exec(rawYaml)) !== null) {
    if (unquoteYaml(m[1]) === name) return true;
  }
  return false;
}

function insertIntoPrependedProxies(rawYaml, proxyObj) {
  const eol = rawYaml.includes('\r\n') ? '\r\n' : '\n';
  if (yamlHasProxyName(rawYaml, proxyObj.name)) {
    throw new Error(`扩展代理文件中已存在同名节点：${proxyObj.name}`);
  }
  const entry = buildProxyYamlEntry(proxyObj, '  ', '    ', eol);
  const trimmed = rawYaml.replace(/^\uFEFF/, '').trim();
  if (!trimmed) {
    return `prepend:${eol}${entry}${eol}append: []${eol}delete: []${eol}`;
  }
  if (/^prepend:\s*\[\s*\]\s*$/m.test(rawYaml)) {
    return rawYaml.replace(/^prepend:\s*\[\s*\]\s*$/m, `prepend:${eol}${entry}`);
  }
  if (/^prepend:\s*$/m.test(rawYaml)) {
    return rawYaml.replace(/^prepend:\s*$/m, `prepend:${eol}${entry}`);
  }
  return `prepend:${eol}${entry}${eol}` + rawYaml;
}

function injectProxyIntoClashYaml(rawYaml, proxyObj, targetFront, exitGroupName, liveTun) {
  const eol = rawYaml.includes('\r\n') ? '\r\n' : '\n';
  const lines = rawYaml.split(/\r?\n/);

  // 1) Insert into top-level `proxies:`
  let proxiesIdx = -1;
  let proxiesEmpty = false;
  for (let i = 0; i < lines.length; i++) {
    if (/^proxies:\s*$/.test(lines[i])) {
      proxiesIdx = i;
      break;
    }
    if (/^proxies:\s*\[\s*\]\s*$/.test(lines[i])) {
      proxiesIdx = i;
      proxiesEmpty = true;
      break;
    }
  }
  if (proxiesIdx < 0) throw new Error('clash-verge.yaml 中找不到 proxies: 段');

  let itemIndent = '';
  if (!proxiesEmpty && proxiesIdx + 1 < lines.length) {
    const m = lines[proxiesIdx + 1].match(/^(\s*)-\s/);
    if (m) itemIndent = m[1];
  }
  const fieldIndent = itemIndent + '  ';
  const entryLines = buildProxyYamlEntry(proxyObj, itemIndent, fieldIndent, eol, targetFront).split(eol);
  if (proxiesEmpty) {
    lines.splice(proxiesIdx, 1, 'proxies:', ...entryLines);
  } else {
    lines.splice(proxiesIdx + 1, 0, ...entryLines);
  }

  // 2) Insert node name at top of target selector group in `proxy-groups:`
  let inGroups = false;
  let grpStart = -1;
  let grpIndent = '';
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (!inGroups) {
      if (/^proxy-groups:\s*$/.test(line)) inGroups = true;
      continue;
    }
    if (/^\S/.test(line) && !/^-\s/.test(line)) break;
    const m = line.match(/^(\s*)-\s*name:\s*(.+)$/);
    if (m && unquoteYaml(m[2]) === exitGroupName) {
      grpStart = i;
      grpIndent = m[1];
      break;
    }
  }

  if (grpStart >= 0) {
    let grpEnd = lines.length;
    for (let i = grpStart + 1; i < lines.length; i++) {
      const line = lines[i];
      if (new RegExp(`^${escapeRegExp(grpIndent)}-\\s`).test(line)) {
        grpEnd = i;
        break;
      }
      if (/^\S/.test(line) && !/^-\s/.test(line)) {
        grpEnd = i;
        break;
      }
    }
    const gFieldIndent = grpIndent + '  ';
    const pxHdrRe = new RegExp(`^${escapeRegExp(gFieldIndent)}proxies:\\s*$`);
    const pxEmptyRe = new RegExp(`^${escapeRegExp(gFieldIndent)}proxies:\\s*\\[\\s*\\]\\s*$`);
    for (let i = grpStart + 1; i < grpEnd; i++) {
      if (pxEmptyRe.test(lines[i])) {
        lines.splice(i, 1, `${gFieldIndent}proxies:`, `${gFieldIndent}- ${yamlSmartQuote(proxyObj.name)}`);
        break;
      }
      if (pxHdrRe.test(lines[i])) {
        let memberIndent = gFieldIndent;
        if (i + 1 < grpEnd) {
          const mm = lines[i + 1].match(/^(\s*)-\s/);
          if (mm) memberIndent = mm[1];
        }
        lines.splice(i + 1, 0, `${memberIndent}- ${yamlSmartQuote(proxyObj.name)}`);
        break;
      }
    }
  }

  return preserveTunState(lines.join(eol), liveTun);
}

function listPrependedProxyNames(rawYaml) {
  const names = new Set();
  if (!rawYaml) return names;
  const lines = rawYaml.replace(/^\uFEFF/, '').split(/\r?\n/);
  let inPrepend = false;
  for (const line of lines) {
    if (!inPrepend) {
      if (/^prepend:\s*$/.test(line)) inPrepend = true;
      continue;
    }
    if (/^\S/.test(line) && !/^-\s/.test(line)) break;
    const nm = line.match(/^\s*(?:-\s*)?name:\s*(.+)$/);
    if (nm) names.add(unquoteYaml(nm[1]));
  }
  return names;
}

function removeFromPrependedProxies(rawYaml, targetName) {
  const eol = rawYaml.includes('\r\n') ? '\r\n' : '\n';
  const lines = rawYaml.replace(/^\uFEFF/, '').split(/\r?\n/);
  let prependIdx = -1;
  let prependEnd = lines.length;
  for (let i = 0; i < lines.length; i++) {
    if (prependIdx < 0) {
      if (/^prepend:\s*$/.test(lines[i])) prependIdx = i;
      continue;
    }
    if (/^\S/.test(lines[i]) && !/^-\s/.test(lines[i])) {
      prependEnd = i;
      break;
    }
  }
  if (prependIdx < 0) return { updated: rawYaml, removed: false };

  // Find list item indent inside prepend block
  let itemIndent = null;
  const itemStarts = [];
  for (let i = prependIdx + 1; i < prependEnd; i++) {
    const m = lines[i].match(/^(\s*)-\s+/);
    if (!m) continue;
    if (itemIndent === null) itemIndent = m[1];
    if (m[1] === itemIndent) itemStarts.push(i);
  }
  if (itemStarts.length === 0) return { updated: rawYaml, removed: false };

  let removeStart = -1;
  let removeEnd = -1;
  for (let k = 0; k < itemStarts.length; k++) {
    const s = itemStarts[k];
    const e = k + 1 < itemStarts.length ? itemStarts[k + 1] : prependEnd;
    let matched = false;
    for (let i = s; i < e; i++) {
      const nm = lines[i].match(/^\s*(?:-\s*)?name:\s*(.+)$/);
      if (nm && unquoteYaml(nm[1]) === targetName) {
        matched = true;
        break;
      }
    }
    if (matched) {
      removeStart = s;
      removeEnd = e;
      break;
    }
  }
  if (removeStart < 0) return { updated: rawYaml, removed: false };

  lines.splice(removeStart, removeEnd - removeStart);
  const newEnd = prependEnd - (removeEnd - removeStart);
  const hasRemaining = lines.slice(prependIdx + 1, newEnd).some((l) => /^\s*-\s+/.test(l));
  if (!hasRemaining) {
    lines[prependIdx] = 'prepend: []';
  }
  return { updated: lines.join(eol), removed: true };
}

function removeProxyFromClashYaml(rawYaml, targetName, liveTun) {
  const eol = rawYaml.includes('\r\n') ? '\r\n' : '\n';
  const lines = rawYaml.split(/\r?\n/);

  // 1) Remove node block from top-level `proxies:`
  let proxiesIdx = -1;
  let proxiesEnd = lines.length;
  for (let i = 0; i < lines.length; i++) {
    if (proxiesIdx < 0) {
      if (/^proxies:\s*$/.test(lines[i])) proxiesIdx = i;
      continue;
    }
    if (/^\S/.test(lines[i]) && !/^-\s/.test(lines[i])) {
      proxiesEnd = i;
      break;
    }
  }

  let removedFromProxies = false;
  if (proxiesIdx >= 0) {
    let itemIndent = null;
    const itemStarts = [];
    for (let i = proxiesIdx + 1; i < proxiesEnd; i++) {
      const m = lines[i].match(/^(\s*)-\s+/);
      if (!m) continue;
      if (itemIndent === null) itemIndent = m[1];
      if (m[1] === itemIndent) itemStarts.push(i);
    }
    for (let k = itemStarts.length - 1; k >= 0; k--) {
      const s = itemStarts[k];
      const e = k + 1 < itemStarts.length ? itemStarts[k + 1] : proxiesEnd;
      let matched = false;
      for (let i = s; i < e; i++) {
        const nm = lines[i].match(/^\s*(?:-\s*)?name:\s*(.+)$/);
        if (nm && unquoteYaml(nm[1]) === targetName) {
          matched = true;
          break;
        }
      }
      if (matched) {
        lines.splice(s, e - s);
        removedFromProxies = true;
      }
    }
  }

  // 2) Remove references from all groups inside `proxy-groups:` (guard against empty group)
  let groupsIdx = -1;
  let groupsEnd = lines.length;
  for (let i = 0; i < lines.length; i++) {
    if (groupsIdx < 0) {
      if (/^proxy-groups:\s*$/.test(lines[i])) groupsIdx = i;
      continue;
    }
    if (/^\S/.test(lines[i]) && !/^-\s/.test(lines[i])) {
      groupsEnd = i;
      break;
    }
  }

  let removedGroupRefs = 0;
  if (groupsIdx >= 0) {
    let grpIndent = null;
    const grpStarts = [];
    for (let i = groupsIdx + 1; i < groupsEnd; i++) {
      const m = lines[i].match(/^(\s*)-\s+/);
      if (!m) continue;
      if (grpIndent === null) grpIndent = m[1];
      if (m[1] === grpIndent) grpStarts.push(i);
    }
    // Iterate backwards so splices don't shift earlier indices
    for (let g = grpStarts.length - 1; g >= 0; g--) {
      const gs = grpStarts[g];
      const ge = g + 1 < grpStarts.length ? grpStarts[g + 1] : groupsEnd;
      let grpName = '';
      let pxHdr = -1;
      for (let i = gs; i < ge; i++) {
        if (!grpName) {
          const nm = lines[i].match(/^\s*(?:-\s*)?name:\s*(.+)$/);
          if (nm) grpName = unquoteYaml(nm[1]);
        }
        if (/^\s+proxies:\s*$/.test(lines[i])) {
          pxHdr = i;
          break;
        }
      }
      if (pxHdr < 0) continue;
      let memberIndent = null;
      const memberLines = [];
      for (let i = pxHdr + 1; i < ge; i++) {
        const mm = lines[i].match(/^(\s*)-\s+(.+)$/);
        if (!mm) {
          if (memberLines.length > 0 && /^\s*[A-Za-z0-9_-]+:/.test(lines[i])) break;
          continue;
        }
        if (memberIndent === null) memberIndent = mm[1];
        if (mm[1] !== memberIndent) continue;
        memberLines.push({ idx: i, val: unquoteYaml(mm[2]) });
      }
      const matches = memberLines.filter((x) => x.val === targetName);
      if (matches.length === 0) continue;
      if (matches.length >= memberLines.length) {
        throw new Error(`删除会导致策略组「${grpName || '未知分组'}」为空，已取消`);
      }
      for (let j = matches.length - 1; j >= 0; j--) {
        lines.splice(matches[j].idx, 1);
        removedGroupRefs++;
      }
    }
  }

  return {
    patched: preserveTunState(lines.join(eol), liveTun),
    removedFromProxies,
    removedGroupRefs
  };
}

async function lockExit(ep, proxiesMap, exitGroup, targetExit) {
  const cur = proxiesMap[exitGroup]?.now;
  if (cur === targetExit) return false;
  if (DRY_RUN) {
    log(`[DRY-RUN] 会把 ${exitGroup} 从「${cur}」锁回「${targetExit}」`);
    return true;
  }
  const r = await api(ep, 'PUT', `/proxies/${encodeURIComponent(exitGroup)}`, {
    name: targetExit
  });
  if (r.status === 204 || r.status === 200) {
    log(`已锁定出口：${exitGroup} ${cur} -> ${targetExit}`);
    return true;
  }
  log(`WARN 锁定出口失败 HTTP ${r.status}: ${r.text}`);
  return false;
}

async function pickBestFront(ep, candidates, excludeName = '') {
  const results = await Promise.all(
    candidates.map(async (name) => ({
      name,
      delay: await probeDelay(ep, name)
    }))
  );
  const alive = results
    .filter((x) => x.delay !== null)
    .sort((a, b) => a.delay - b.delay);
  if (alive.length === 0) return { best: null, all: results };
  const preferred = excludeName ? alive.find((x) => x.name !== excludeName) || alive[0] : alive[0];
  return { best: preferred, all: results };
}

async function applyFrontHop(ep, clashYaml, exitGroup, targetExit, targetFront, liveTun) {
  if (DRY_RUN) {
    log(`[DRY-RUN] 会把 ${targetExit} 前置切换为「${targetFront}」`);
    return true;
  }
  const raw = fs.readFileSync(clashYaml, 'utf8');
  const patched = patchYamlForDialerAndTun(raw, targetExit, targetFront, liveTun);
  const rel = await api(ep, 'PUT', '/configs?force=true', { payload: patched }, 15000);
  if (rel.status !== 204 && rel.status !== 200) {
    log(`ERROR 热重载失败 HTTP ${rel.status}: ${rel.text}`);
    return false;
  }
  await new Promise((r) => setTimeout(r, 400));
  const sel = await api(ep, 'PUT', `/proxies/${encodeURIComponent(exitGroup)}`, {
    name: targetExit
  });
  if (sel.status !== 204 && sel.status !== 200) {
    log(`WARN 重载后重锁出口失败 HTTP ${sel.status}: ${sel.text}`);
  }
  fs.writeFileSync(clashYaml, patched, 'utf8');
  return true;
}

function readStdin() {
  return new Promise((resolve, reject) => {
    const chunks = [];
    process.stdin.on('data', (c) => chunks.push(c));
    process.stdin.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    process.stdin.on('error', reject);
  });
}

async function handleAddProxy() {
  const cfg = loadConfig();
  const clashDir = findClashDir(cfg);
  const clashYaml = path.join(clashDir, 'clash-verge.yaml');
  if (!clashDir || !fs.existsSync(clashYaml)) {
    throw new Error('未找到 Clash Verge 配置目录（clash-verge.yaml）');
  }

  const rawInput = (await readStdin()).replace(/^\uFEFF/, '').trim();
  if (!rawInput) throw new Error('未收到节点参数');
  const req = JSON.parse(rawInput);

  const type = String(req.type || 'socks5').toLowerCase() === 'http' ? 'http' : 'socks5';
  const server = String(req.server || '').trim();
  const port = Number(req.port);
  const username = req.username ? String(req.username) : '';
  const password = req.password ? String(req.password) : '';
  const udp = Boolean(req.udp);
  const setActive = req.setActive !== false;
  const autoFront = req.autoFront !== false;
  const frontRegion = FRONT_PATTERNS[req.frontRegion] ? req.frontRegion : cfg.frontRegion;

  if (!server) throw new Error('服务器地址不能为空');
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error('端口必须是 1–65535 的整数');

  const name = String(req.name || '').trim() || `${type.toUpperCase()} ${server}:${port}`;
  const proxyObj = { type, name, server, port, username, password, udp };

  const ep = findMihomoEndpoint(clashDir);
  const [cfgRes, pxRes] = await Promise.all([
    api(ep, 'GET', '/configs'),
    api(ep, 'GET', '/proxies')
  ]);
  const liveTun = cfgRes.json?.tun || null;
  const proxiesMap = pxRes.json?.proxies || {};
  const exitGroup = detectExitGroup(proxiesMap, cfg.exitGroup);

  if (proxiesMap[name]) {
    throw new Error(`Clash 中已存在同名节点：${name}`);
  }

  // Pick fastest front hop before reloading so the new node works on first tick
  let pickedFront = null;
  if (autoFront) {
    const frontNodes = getFrontCandidates(proxiesMap, name, frontRegion);
    if (frontNodes.length > 0) {
      const { best } = await pickBestFront(ep, frontNodes);
      pickedFront = best;
    }
  }

  // 1) Persist into Clash Verge active profile's `proxies` enhancement file (survives subscription update)
  const enhanceFile = findActiveProxiesEnhanceFile(clashDir);
  let enhanceBackup = null;
  let persistedFile = '';
  let warning = '';

  if (enhanceFile && fs.existsSync(enhanceFile)) {
    enhanceBackup = fs.readFileSync(enhanceFile, 'utf8');
    const updatedEnhance = insertIntoPrependedProxies(enhanceBackup, proxyObj);
    fs.writeFileSync(enhanceFile, updatedEnhance, 'utf8');
    persistedFile = enhanceFile;
  } else {
    warning = '未找到当前订阅的「编辑代理」扩展文件，已热加载生效；下次更新订阅前请在 Clash Verge 右键订阅 → 编辑代理 中保存。';
  }

  // 2) Inject live into clash-verge.yaml and hot-reload Mihomo
  try {
    const rawClash = fs.readFileSync(clashYaml, 'utf8');
    const patchedClash = injectProxyIntoClashYaml(
      rawClash,
      proxyObj,
      pickedFront ? pickedFront.name : '',
      exitGroup,
      liveTun
    );
    const rel = await api(ep, 'PUT', '/configs?force=true', { payload: patchedClash }, 15000);
    if (rel.status !== 204 && rel.status !== 200) {
      throw new Error(`Mihomo 热重载失败 HTTP ${rel.status}: ${rel.text}`);
    }
    fs.writeFileSync(clashYaml, patchedClash, 'utf8');
  } catch (err) {
    // Roll back enhancement file if Mihomo rejected the new node
    if (enhanceFile && enhanceBackup !== null) {
      try {
        fs.writeFileSync(enhanceFile, enhanceBackup, 'utf8');
      } catch {}
    }
    throw err;
  }

  // 3) Optionally switch & lock exit group immediately
  await new Promise((r) => setTimeout(r, 400));
  if (setActive) {
    saveConfig({ ...cfg, exitNode: name, exitGroup, frontRegion });
    await api(ep, 'PUT', `/proxies/${encodeURIComponent(exitGroup)}`, { name });
  } else if (cfg.exitNode) {
    await api(ep, 'PUT', `/proxies/${encodeURIComponent(exitGroup)}`, { name: cfg.exitNode });
  }

  log(
    `新增节点：${name} (${type.toUpperCase()} ${server}:${port}) | 前置=${pickedFront ? `${pickedFront.name}(${pickedFront.delay}ms)` : '直连'} | 持久化=${persistedFile ? 'OK' : 'WARN'} | 设为出口=${setActive ? '是' : '否'}`
  );

  console.log(
    JSON.stringify({
      ok: true,
      name,
      exitGroup,
      front: pickedFront?.name || '',
      frontDelay: pickedFront?.delay ?? null,
      persistedFile,
      setActive,
      warning
    })
  );
}

async function handleDeleteProxy() {
  const cfg = loadConfig();
  const clashDir = findClashDir(cfg);
  const clashYaml = path.join(clashDir, 'clash-verge.yaml');
  if (!clashDir || !fs.existsSync(clashYaml)) {
    throw new Error('未找到 Clash Verge 配置目录（clash-verge.yaml）');
  }

  const rawInput = (await readStdin()).replace(/^\uFEFF/, '').trim();
  if (!rawInput) throw new Error('未收到要删除的节点名称');
  const req = JSON.parse(rawInput);
  const targetName = String(req.name || '').trim();
  if (!targetName) throw new Error('节点名称不能为空');

  const ep = findMihomoEndpoint(clashDir);
  const [cfgRes, pxRes] = await Promise.all([
    api(ep, 'GET', '/configs'),
    api(ep, 'GET', '/proxies')
  ]);
  const liveTun = cfgRes.json?.tun || null;
  const proxiesMap = pxRes.json?.proxies || {};
  const exitGroup = detectExitGroup(proxiesMap, cfg.exitGroup);
  const exitObj = proxiesMap[targetName];

  const enhanceFile = findActiveProxiesEnhanceFile(clashDir);
  let enhanceBackup = null;
  let inPrepend = false;
  if (enhanceFile && fs.existsSync(enhanceFile)) {
    enhanceBackup = fs.readFileSync(enhanceFile, 'utf8');
    inPrepend = listPrependedProxyNames(enhanceBackup).has(targetName);
  }

  if (!exitObj && !inPrepend) {
    throw new Error(`未找到节点「${targetName}」`);
  }

  const isLanding = isChainableExit(exitObj);
  if (!inPrepend && !isLanding) {
    throw new Error('该节点属于机场订阅节点，为避免误删前置跳板已拦截；仅支持删除「＋添加」/「编辑代理」中的自定义节点或 SOCKS5/HTTP 落地节点。');
  }

  // Determine fallback exit node if deleting the active one
  const groupAll = proxiesMap[exitGroup]?.all || [];
  const remaining = groupAll.filter((n) => n !== targetName && proxiesMap[n] && !GROUP_TYPES.has(proxiesMap[n].type));
  if (exitObj && remaining.length === 0) {
    throw new Error(`「${targetName}」是 ${exitGroup} 中最后一个可用节点，不能删除`);
  }
  const needSwitch = cfg.exitNode === targetName || proxiesMap[exitGroup]?.now === targetName;
  let switchedTo = '';
  if (needSwitch) {
    switchedTo =
      remaining.find((n) => isChainableExit(proxiesMap[n])) ||
      remaining.find((n) => !INFO_NODE_RE.test(n)) ||
      remaining[0] ||
      '';
  }

  // 1) Remove from active profile's `proxies` enhancement file (persistent)
  let removedFromEnhance = false;
  let warning = '';
  if (inPrepend && enhanceFile && enhanceBackup !== null) {
    const r = removeFromPrependedProxies(enhanceBackup, targetName);
    if (r.removed) {
      fs.writeFileSync(enhanceFile, r.updated, 'utf8');
      removedFromEnhance = true;
    }
  } else if (!inPrepend) {
    warning = '该节点不在当前订阅的「编辑代理」prepend 列表中，已从当前运行配置移除；若它来自订阅本身，刷新订阅后可能会重新出现。';
  }

  // 2) Remove from clash-verge.yaml and hot-reload Mihomo
  let removedGroupRefs = 0;
  try {
    const rawClash = fs.readFileSync(clashYaml, 'utf8');
    const res = removeProxyFromClashYaml(rawClash, targetName, liveTun);
    removedGroupRefs = res.removedGroupRefs;
    const rel = await api(ep, 'PUT', '/configs?force=true', { payload: res.patched }, 15000);
    if (rel.status !== 204 && rel.status !== 200) {
      throw new Error(`Mihomo 热重载失败 HTTP ${rel.status}: ${rel.text}`);
    }
    fs.writeFileSync(clashYaml, res.patched, 'utf8');
  } catch (err) {
    if (removedFromEnhance && enhanceFile && enhanceBackup !== null) {
      try {
        fs.writeFileSync(enhanceFile, enhanceBackup, 'utf8');
      } catch {}
    }
    throw err;
  }

  // 3) Switch exit lock to fallback node if needed
  await new Promise((r) => setTimeout(r, 400));
  if (switchedTo) {
    saveConfig({ ...cfg, exitNode: switchedTo, exitGroup });
    await api(ep, 'PUT', `/proxies/${encodeURIComponent(exitGroup)}`, { name: switchedTo });
  } else if (cfg.exitNode) {
    await api(ep, 'PUT', `/proxies/${encodeURIComponent(exitGroup)}`, { name: cfg.exitNode });
  }

  log(
    `删除节点：${targetName} | 扩展代理=${removedFromEnhance ? '已移除' : '不在prepend'} | 分组引用=-${removedGroupRefs} | 出口=${switchedTo ? `切至 ${switchedTo}` : '不变'}`
  );

  console.log(
    JSON.stringify({
      ok: true,
      name: targetName,
      exitGroup,
      removedFromEnhance,
      removedGroupRefs,
      switchedTo,
      warning
    })
  );
}

let consecutiveFails = 0;
let lastExitNode = '';

async function tick(isFirst = false) {
  const cfg = loadConfig();
  const clashDir = findClashDir(cfg);
  const clashYaml = path.join(clashDir, 'clash-verge.yaml');
  const ep = findMihomoEndpoint(clashDir);

  const [cfgRes, pxRes] = await Promise.all([
    api(ep, 'GET', '/configs'),
    api(ep, 'GET', '/proxies')
  ]);
  const liveTun = cfgRes.json?.tun || null;
  const proxiesMap = pxRes.json?.proxies || {};
  const exitGroup = detectExitGroup(proxiesMap, cfg.exitGroup);
  const targetExit = resolveTargetExit(proxiesMap, exitGroup, cfg.exitNode);
  const frontRegion = cfg.frontRegion;

  if (lastExitNode && lastExitNode !== targetExit) {
    consecutiveFails = 0;
  }
  lastExitNode = targetExit;

  // List selectable exit nodes for the GUI dropdown (plain JSON to stdout)
  if (LIST_NODES) {
    const enhanceFile = clashDir ? findActiveProxiesEnhanceFile(clashDir) : null;
    let prependNames = new Set();
    if (enhanceFile && fs.existsSync(enhanceFile)) {
      try {
        prependNames = listPrependedProxyNames(fs.readFileSync(enhanceFile, 'utf8'));
      } catch {}
    }
    const groupAll = proxiesMap[exitGroup]?.all || [];
    const nodes = [];
    for (const name of groupAll) {
      const p = proxiesMap[name];
      if (!p || GROUP_TYPES.has(p.type)) continue;
      if (INFO_NODE_RE.test(name)) continue;
      nodes.push({
        name,
        type: p.type,
        chainable: isChainableExit(p),
        custom: prependNames.has(name)
      });
    }
    nodes.sort((a, b) => Number(b.chainable) - Number(a.chainable));
    console.log(
      JSON.stringify({
        exitNode: targetExit,
        exitGroup,
        frontRegion,
        nodes,
        clashDir,
        hasEnhanceFile: Boolean(enhanceFile)
      })
    );
    return;
  }

  const exitNow = proxiesMap[exitGroup]?.now || '';
  const exitObj = proxiesMap[targetExit];
  if (!exitObj) {
    throw new Error(`运行中未找到出口节点「${targetExit || '(未设置)'}」，请先在面板「+ 添加」或选择节点`);
  }

  const chainable = isChainableExit(exitObj);
  const curFront = chainable ? (exitObj['dialer-proxy'] || '') : '';
  const frontNodes = getFrontCandidates(proxiesMap, targetExit, frontRegion);

  if (STATUS_ONLY) {
    const [frontDelay, exitDelay] = await Promise.all([
      chainable && curFront ? probeDelay(ep, curFront) : Promise.resolve(null),
      probeDelay(ep, targetExit)
    ]);
    const frontTxt = chainable ? `${curFront || '无'} (${frontDelay ?? 'TIMEOUT'}ms)` : '直连机场(无需前置)';
    log(
      `状态 | 出口组(${exitGroup})=${exitNow} | 目标=${targetExit} | 前置=${frontTxt} | 出口延迟=${exitDelay ?? 'TIMEOUT'}ms | 地区=${frontRegion} | TUN=${liveTun?.enable ? 'ON/' + liveTun.stack : 'OFF'} | 备选=${frontNodes.length}台`
    );
    return;
  }

  // Always enforce exit lock
  await lockExit(ep, proxiesMap, exitGroup, targetExit);

  // When user clicks "应用" in the GUI dropdown
  if (APPLY_CONFIG) {
    if (chainable && frontNodes.length > 0 && !frontNodes.includes(curFront)) {
      const { best } = await pickBestFront(ep, frontNodes);
      if (best) {
        const ok = await applyFrontHop(ep, clashYaml, exitGroup, targetExit, best.name, liveTun);
        if (ok) log(`切换配置生效：出口=${targetExit} | 前置=${best.name} (${best.delay}ms)`);
        return;
      }
    }
    const exitDelay = await probeDelay(ep, targetExit);
    log(`切换配置生效：出口=${targetExit} (${exitDelay ?? 'TIMEOUT'}ms)${chainable ? ` | 前置=${curFront || '无'}` : ' | 直连'}`);
    return;
  }

  // Plain airport node (no SOCKS5/HTTP front hop)
  if (!chainable) {
    const exitDelay = await probeDelay(ep, targetExit);
    if (isFirst || consecutiveFails > 0) {
      log(`正常(直连) | 出口=${targetExit} (${exitDelay ?? 'TIMEOUT'}ms) | TUN=${liveTun?.enable ? 'ON' : 'OFF'}`);
    }
    consecutiveFails = exitDelay === null ? consecutiveFails + 1 : 0;
    return;
  }

  // Explicit manual front hop switch
  if (SWITCH_TO) {
    if (!proxiesMap[SWITCH_TO]) {
      throw new Error(`找不到前置节点「${SWITCH_TO}」`);
    }
    const d = await probeDelay(ep, SWITCH_TO);
    log(`手动切换前置：${curFront} -> ${SWITCH_TO} (${d ?? 'TIMEOUT'}ms)`);
    const ok = await applyFrontHop(ep, clashYaml, exitGroup, targetExit, SWITCH_TO, liveTun);
    if (ok) log(`完成：${curFront} -> ${SWITCH_TO}，出口已锁死 ${targetExit}`);
    return;
  }

  // Force benchmark & switch to fastest front node in selected region
  if (FORCE_FASTEST) {
    if (frontNodes.length === 0) {
      log(`ERROR 当前前置地区(${frontRegion})没有可用节点`);
      return;
    }
    const { best, all } = await pickBestFront(ep, frontNodes);
    const summary = all.slice(0, 12).map((x) => `${x.name.split('|')[0].trim()}=${x.delay ?? 'X'}`).join(' ');
    log(`全量测速(${frontRegion}, ${all.length}台)：${summary}`);
    if (!best) {
      log(`ERROR 所有 ${frontRegion} 前置节点均超时，保持现状`);
      return;
    }
    if (best.name === curFront) {
      log(`当前前置「${curFront}」已是最快 (${best.delay}ms)，无需切换`);
      return;
    }
    const ok = await applyFrontHop(ep, clashYaml, exitGroup, targetExit, best.name, liveTun);
    if (ok) log(`已切换至最快前置：${curFront} -> ${best.name} (${best.delay}ms)，出口保持 ${targetExit}`);
    return;
  }

  // Normal health check
  const [frontDelay, exitDelay] = await Promise.all([
    curFront ? probeDelay(ep, curFront) : Promise.resolve(null),
    probeDelay(ep, targetExit)
  ]);

  if (frontDelay !== null && exitDelay !== null) {
    if (consecutiveFails > 0 || isFirst) {
      log(`正常 | 前置=${curFront} (${frontDelay}ms) -> 出口=${targetExit} (${exitDelay}ms) | TUN=${liveTun?.enable ? 'ON' : 'OFF'}`);
    }
    consecutiveFails = 0;
    return;
  }

  consecutiveFails++;
  if (!curFront) {
    log(`检测到前置为空 | 出口=${targetExit}(${exitDelay ?? 'TIMEOUT'}ms)，立即测速补挂`);
  } else {
    log(
      `异常(${consecutiveFails}/${FAIL_THRESHOLD}) | 前置=${curFront}(${frontDelay ?? 'TIMEOUT'}ms) | 出口=${targetExit}(${exitDelay ?? 'TIMEOUT'}ms)`
    );
  }

  if (curFront && consecutiveFails < FAIL_THRESHOLD && !ONCE) return;

  if (frontNodes.length === 0) {
    log(`ERROR 当前前置地区(${frontRegion})没有备选节点，无法自动切换`);
    return;
  }

  const { best, all } = await pickBestFront(ep, frontNodes, frontDelay === null ? curFront : '');
  const summary = all.slice(0, 12).map((x) => `${x.name.split('|')[0].trim()}=${x.delay ?? 'X'}`).join(' ');
  log(`触发故障切换(${frontRegion}, ${all.length}台)，测速：${summary}`);

  if (!best) {
    log(`ERROR 所有 ${frontRegion} 前置节点均不可用，等待下轮重试（出口仍锁 ${targetExit}）`);
    return;
  }
  if (best.name === curFront && frontDelay !== null) {
    log(`WARN 当前前置「${curFront}」本身正常 (${frontDelay}ms)，疑为出口节点短暂抖动，不盲切前置`);
    consecutiveFails = 0;
    return;
  }

  const ok = await applyFrontHop(ep, clashYaml, exitGroup, targetExit, best.name, liveTun);
  if (ok) {
    await new Promise((r) => setTimeout(r, 800));
    const verifyDelay = await probeDelay(ep, targetExit, 5000);
    log(`切换完成：${curFront} -> ${best.name} (${best.delay}ms) | 新链出口=${verifyDelay ?? 'TIMEOUT'}ms`);
    consecutiveFails = 0;
  }
}

async function main() {
  if (ADD_PROXY) {
    await handleAddProxy();
    return;
  }
  if (DELETE_PROXY) {
    await handleDeleteProxy();
    return;
  }

  const isOneShot = ONCE || STATUS_ONLY || LIST_NODES || DRY_RUN || SWITCH_TO || FORCE_FASTEST || APPLY_CONFIG;
  if (!isOneShot) {
    fs.writeFileSync(PID_FILE, String(process.pid), 'utf8');
    const cleanup = () => {
      try {
        if (fs.existsSync(PID_FILE) && fs.readFileSync(PID_FILE, 'utf8').trim() === String(process.pid)) {
          fs.unlinkSync(PID_FILE);
        }
      } catch {}
      process.exit(0);
    };
    process.on('SIGINT', cleanup);
    process.on('SIGTERM', cleanup);
    const cfg = loadConfig();
    log(`启动出口前置守护 | 间隔=${INTERVAL_SEC}s | 连续失败阈值=${FAIL_THRESHOLD} | 地区=${cfg.frontRegion} | 出口=${cfg.exitNode || '自动选择'}`);
  }

  await tick(true);
  if (isOneShot) return;

  while (true) {
    await new Promise((r) => setTimeout(r, INTERVAL_SEC * 1000));
    try {
      await tick(false);
    } catch (e) {
      log(`WARN 本轮检测跳过：${e.message}`);
    }
  }
}

main().catch((e) => {
  if (LIST_NODES) {
    console.log(JSON.stringify({ error: e.message, nodes: [] }));
  } else if (ADD_PROXY || DELETE_PROXY) {
    console.log(JSON.stringify({ ok: false, error: e.message }));
  } else {
    log(`FATAL ${e.message}`);
  }
  process.exit(1);
});
