'use strict';

const LAYERS = ['物理', '接口', '网关', '认证', '路由'];
const LAYER_SYM = { G: '✓', E: '🎮', R: '✗', '?': '?', '-': '–' };
// 按墙口分组的克制硬件色系（最多 3 个主力墙口色，同墙口虚拟口用同色系降饱和派生色，不再彩虹撞色）
const WALL_PALETTE = [
  { main: '#3EC2D4', virt: '#2E8FA0', glow: 'rgba(62, 194, 212, .55)' }, // 墙口① 光学青
  { main: '#5D92F5', virt: '#456BB8', glow: 'rgba(93, 146, 245, .55)' }, // 墙口② 钢钴蓝
  { main: '#DCA052', virt: '#A6783F', glow: 'rgba(220, 160, 82, .52)' }, // 墙口③ 暖琥珀
  { main: '#5BBF8E', virt: '#428C68', glow: 'rgba(91, 191, 142, .52)' }, // 预留墙口④ 雾松绿
  { main: '#8B8CE8', virt: '#6365AC', glow: 'rgba(139, 140, 232, .50)' }, // 预留墙口⑤ 静谧靛
];
const ROW_H = 56, GROUP_GAP = 12, PAD_TOP = 48, PAD_BOTTOM = 22, HEADER_H = 36;
const X = { root: 24, wall: 196, line: 500, acct: 952 };
const W = { root: 116, wall: 250, line: 420, acct: 76 };
const SOCK = 26, NAME_X = 56, VNAME_X = 68, RATE_X = 170, MARK_X = 296, LED_X = 306;
const WIDTH = 1040;
const SVGNS = 'http://www.w3.org/2000/svg';

let prevLayers = {};
let prevVals = {};
let lastSig = null;
let lastDetailSig = null;
let lastPoolSig = null;
let lastTlSig = null;
let selected = null;
let lastState = null;
let lastHist = null;
let poolBusy = false;
let deckBusy = false;
let retiredOpen = false;
let draggingId = null;
let draggingAcct = null;
const swapChoice = {};
const wallColorMap = {};
const devPaletteMap = {};

function el(name, attrs, text) {
  const n = document.createElementNS(SVGNS, name);
  if (attrs) for (const k in attrs) n.setAttribute(k, attrs[k]);
  if (text !== undefined) n.textContent = text;
  return n;
}

function div(cls, text) {
  const d = document.createElement('div');
  if (cls) d.className = cls;
  if (text !== undefined) d.textContent = text;
  return d;
}

function span(cls, text) {
  const s = document.createElement('span');
  if (cls) s.className = cls;
  if (text !== undefined) s.textContent = text;
  return s;
}

// 墙口同色系映射：同一物理墙口及其 macvlan 子口共用一个克制主色，避免 10 线彩虹化
function syncPalette(s) {
  if (!s || !s.tree) return;
  let nextIdx = Object.keys(wallColorMap).length;
  for (const grp of s.tree) {
    if (!wallColorMap[grp.key]) {
      wallColorMap[grp.key] = WALL_PALETTE[nextIdx % WALL_PALETTE.length];
      nextIdx++;
    }
  }
  for (const l of (s.lines || [])) {
    const gk = (l.wall && l.wall.group) || 'unknown';
    const pal = wallColorMap[gk] || WALL_PALETTE[0];
    devPaletteMap[l.dev] = {
      color: l.virtual ? pal.virt : pal.main,
      main: pal.main,
      glow: pal.glow,
      virtual: !!l.virtual,
    };
  }
}

function cableColor(dev) {
  return (devPaletteMap[dev] && devPaletteMap[dev].color) || WALL_PALETTE[0].main;
}

function cableMainColor(dev) {
  return (devPaletteMap[dev] && devPaletteMap[dev].main) || WALL_PALETTE[0].main;
}

function phaseDelay(dev) {
  let h = 0;
  for (let i = 0; i < dev.length; i++) h = (h * 37 + dev.charCodeAt(i)) >>> 0;
  return -((h % 22) * 0.14).toFixed(2) + 's';
}

function fmtRate(bps) {
  if (bps == null) return '--';
  if (bps >= 1e6) return (bps / 1e6).toFixed(1) + ' Mbps';
  if (bps >= 1e3) return (bps / 1e3).toFixed(0) + ' Kbps';
  return bps + ' bps';
}

function fmtBytes(n) {
  if (n == null) return '--';
  const u = ['B', 'KB', 'MB', 'GB', 'TB'];
  let i = 0, v = n;
  while (v >= 1024 && i < u.length - 1) { v /= 1024; i++; }
  return v.toFixed(i ? 1 : 0) + ' ' + u[i];
}

function fmtUptime(sec) {
  const d = Math.floor(sec / 86400);
  const h = Math.floor((sec % 86400) / 3600);
  const m = Math.floor((sec % 3600) / 60);
  if (d) return `${d} 天 ${h} 小时`;
  if (h) return `${h} 小时 ${m} 分`;
  return `${m} 分`;
}

function num(v) { return v == null ? '--' : String(v); }

function expandLayers(v) {
  if (!v) return '无数据';
  return LAYERS.map((n, i) => n + (LAYER_SYM[v[i]] || '?')).join(' ');
}

function edgeState(state) {
  if (state === 'online' || state === 'escort') return 'ok';
  if (state === 'bad') return 'bad';
  return 'unknown';
}

function speakLayers(l) {
  const word = { ok: '通', escort: '游戏护航独占', bad: '不通', unknown: '待确认', gray: '未测' };
  return LAYERS.map((n, i) => n + (word[l.display[i]] || '未知')).join('，');
}

function bez(x1, y1, x2, y2) {
  const dx = (x2 - x1) / 2;
  return {
    d: `M${x1} ${y1} C${x1 + dx} ${y1} ${x2 - dx} ${y2} ${x2} ${y2}`,
    mx: (x1 + 3 * (x1 + dx) + 3 * (x2 - dx) + x2) / 8,
    my: (y1 + y2) / 2,
  };
}

function cable(x1, y1, x2, y2, color, state, rate, opacity, dev) {
  const b = bez(x1, y1, x2, y2);
  const g = el('g');
  if (opacity != null && opacity < 1) g.setAttribute('opacity', String(opacity));
  if (state === 'unknown') {
    g.appendChild(el('path', { d: b.d, class: 'jacket ghost', stroke: color }));
    return g;
  }
  if (state === 'ok') {
    // 底层柔光光晕（随主线呼吸）
    g.appendChild(el('path', {
      d: b.d, class: 'cable-aura', stroke: color, filter: 'url(#optic-glow)',
    }));
  }
  g.appendChild(el('path', { d: b.d, class: 'cable-sh', transform: 'translate(0 1.7)' }));
  g.appendChild(el('path', { d: b.d, class: 'jacket', stroke: color }));
  g.appendChild(el('path', { d: b.d, class: 'cable-hl', transform: 'translate(0 -1.5)' }));
  if (state === 'ok') {
    const load = rate ? Math.min(1, Math.log10(1 + rate.rx_bps / 1e5) / 3) : 0.25;
    const gap = Math.round(44 - load * 18);
    const dur = (2.1 - load * 0.95).toFixed(2) + 's';
    const delay = dev ? phaseDelay(dev) : '0s';

    // 第一层：带拖尾的彩色流光束
    const beam = el('path', { d: b.d, class: 'flow-beam', stroke: color, filter: 'url(#optic-glow)' });
    beam.style.strokeDasharray = `18 ${gap + 14}`;
    beam.style.setProperty('--p', String(32 + gap));
    beam.style.animationDuration = dur;
    beam.style.animationDelay = delay;
    g.appendChild(beam);

    // 第二层：细亮白色核心光点，营造光纤质感
    const core = el('path', { d: b.d, class: 'flow' });
    core.style.strokeDasharray = `5 ${gap + 27}`;
    core.style.setProperty('--p', String(32 + gap));
    core.style.animationDuration = dur;
    core.style.animationDelay = delay;
    g.appendChild(core);
  } else {
    g.appendChild(el('circle', { cx: b.mx, cy: b.my, r: 10, class: 'cut' }));
    g.appendChild(el('path', {
      d: `M${b.mx - 4} ${b.my - 4} L${b.mx + 4} ${b.my + 4} M${b.mx + 4} ${b.my - 4} L${b.mx - 4} ${b.my + 4}`,
      class: 'brk',
    }));
  }
  return g;
}

// 虚拟口没有自己的网线：从父端口引一条竖线折进这一行的孔，在线时附带细腻微光脉冲
function tapPath(x, y1, y2, color, mainColor, state, dev) {
  const g = el('g');
  const d = `M${x} ${y1} L${x} ${y2} L${x + 22} ${y2}`;
  if (state === 'unknown') {
    g.appendChild(el('path', { d, class: 'tap ghost', stroke: color }));
    return g;
  }
  g.appendChild(el('path', { d, class: 'tap', stroke: color }));
  if (state === 'ok') {
    const p = el('path', { d, class: 'tap-pulse', stroke: mainColor });
    p.style.strokeDasharray = '10 52';
    p.style.setProperty('--p', '62');
    p.style.animationDuration = '2.4s';
    p.style.animationDelay = dev ? phaseDelay(dev) : '0s';
    g.appendChild(p);
  } else if (state === 'bad') {
    const my = (y1 + y2) / 2;
    g.appendChild(el('circle', { cx: x, cy: my, r: 8, class: 'cut' }));
    g.appendChild(el('path', {
      d: `M${x - 3} ${my - 3} L${x + 3} ${my + 3} M${x + 3} ${my - 3} L${x - 3} ${my + 3}`,
      class: 'brk',
    }));
  }
  return g;
}

// 接口 → 账号是逻辑关系，在线时有克制的细光束流向账号牌
function link(x1, y1, x2, y2, color, mainColor, state, opacity, dev) {
  const g = el('g');
  if (opacity < 1) g.setAttribute('opacity', String(opacity));
  g.appendChild(el('line', {
    x1, y1, x2, y2, stroke: color, class: state === 'unknown' ? 'wire ghost' : 'wire',
  }));
  if (state === 'ok') {
    const d = `M${x1} ${y1} L${x2} ${y2}`;
    const p = el('path', { d, class: 'wire-pulse', stroke: mainColor });
    p.style.strokeDasharray = '6 36';
    p.style.setProperty('--p', '42');
    p.style.animationDuration = '2.2s';
    p.style.animationDelay = dev ? phaseDelay(dev) : '0s';
    g.appendChild(p);
  } else if (state === 'bad') {
    const mx = (x1 + x2) / 2;
    g.appendChild(el('circle', { cx: mx, cy: y1, r: 7, class: 'cut' }));
    g.appendChild(el('path', {
      d: `M${mx - 2.5} ${y1 - 2.5} L${mx + 2.5} ${y1 + 2.5} M${mx + 2.5} ${y1 - 2.5} L${mx - 2.5} ${y1 + 2.5}`,
      class: 'brk',
    }));
  }
  return g;
}

function bevel(g, box, inset) {
  g.appendChild(el('line', {
    x1: box.x + inset, y1: box.y + 1, x2: box.x + box.w - inset, y2: box.y + 1, class: 'edge-hl',
  }));
  g.appendChild(el('line', {
    x1: box.x + inset, y1: box.y + box.h - 1, x2: box.x + box.w - inset, y2: box.y + box.h - 1,
    class: 'edge-sh',
  }));
}

function screws(g, box, inset) {
  const pts = [
    [box.x + inset, box.y + inset], [box.x + box.w - inset, box.y + inset],
    [box.x + inset, box.y + box.h - inset], [box.x + box.w - inset, box.y + box.h - inset],
  ];
  for (const [cx, cy] of pts) {
    g.appendChild(el('circle', { cx, cy, r: 3, class: 'screw' }));
    g.appendChild(el('path', {
      d: `M${cx - 1.7} ${cy} L${cx + 1.7} ${cy} M${cx} ${cy - 1.7} L${cx} ${cy + 1.7}`, class: 'slot',
    }));
  }
}

function routerPanel(box, lines, seps) {
  const g = el('g', { class: 'node router' });
  g.appendChild(el('rect', { x: box.x, y: box.y, width: box.w, height: box.h, rx: 4, class: 'plate' }));
  bevel(g, box, 6);
  screws(g, box, 11);
  g.appendChild(el('line', {
    x1: box.x + 1, y1: box.y + HEADER_H, x2: box.x + box.w - 1, y2: box.y + HEADER_H, class: 'sep strong',
  }));
  for (const y of seps) {
    g.appendChild(el('line', { x1: box.x + 12, y1: y, x2: box.x + box.w - 12, y2: y, class: 'sep' }));
  }
  const virt = lines.filter(l => l.virtual).length;
  const phys = lines.length - virt;
  g.appendChild(el('text', { x: box.x + 26, y: box.y + 24, class: 'routerlabel' }, '软路由'));
  g.appendChild(el('text', {
    x: box.x + box.w - 26, y: box.y + 24, class: 'routernote', 'text-anchor': 'end',
  }, phys + ' 个物理口' + (virt ? ' · ' + virt + ' 个虚拟口' : '')));
  return g;
}

function rootNode(box) {
  const g = el('g', { class: 'node root' });
  g.appendChild(el('rect', { x: box.x, y: box.y, width: box.w, height: box.h, rx: 2, class: 'plate' }));
  bevel(g, box, 3);
  screws(g, box, 9);
  g.appendChild(el('text', {
    x: box.x + box.w / 2, y: box.y + box.h / 2 + 6, class: 'rootlabel', 'text-anchor': 'middle',
  }, '校园网'));
  return g;
}

function wallNode(box, grp) {
  const g = el('g', { class: 'node wall' });
  const cy = box.y + box.h / 2;
  g.appendChild(el('rect', { x: box.x, y: box.y, width: box.w, height: box.h, rx: 3, class: 'plate' }));
  bevel(g, box, 4);
  screws(g, box, 8);
  const jx = box.x + 26, jy = cy - 11;
  g.appendChild(el('rect', { x: jx, y: jy, width: 30, height: 22, rx: 2, class: 'jack' }));
  g.appendChild(el('rect', { x: jx + 10, y: jy, width: 10, height: 5, rx: 1, class: 'notch' }));
  g.appendChild(el('rect', { x: jx + 5, y: jy + 15, width: 20, height: 3, rx: 1, class: 'pin' }));
  const badge = grp.port != null ? 'port' + grp.port : (grp.kind === 'physwan' ? 'WAN' : '?');
  g.appendChild(el('text', { x: box.x + 72, y: box.y + 21, class: 'badge' }, badge));
  g.appendChild(el('text', { x: box.x + 72, y: box.y + 39, class: 'lbl' }, grp.label));
  g.appendChild(el('text', { x: box.x + 72, y: box.y + 54, class: 'sub' }, grp.note || ''));
  return g;
}

function rowNode(r, l, flash, isSel) {
  const st = edgeState(l.state);
  const color = cableColor(l.dev);
  const g = el('g', { class: 'node line ' + st + (l.virtual ? ' virtual' : '') + (isSel ? ' selected' : '') });
  g.setAttribute('data-dev', l.dev);
  g.setAttribute('tabindex', '0');
  g.setAttribute('role', 'button');
  g.setAttribute('aria-label', l.dev + ' ' + (l.ip || '无 IP') + '，' + speakLayers(l));
  const px = X.line, top = r.top, cy = r.cy;
  g.appendChild(el('rect', { x: px + 2, y: top + 1, width: W.line - 4, height: ROW_H - 2, rx: 2, class: 'rowbg' }));

  if (l.virtual) {
    g.appendChild(el('circle', { cx: px + SOCK + 26, cy, r: 4, class: 'ring', stroke: color }));
  } else {
    const jx = px + SOCK - 12, jy = cy - 10;
    g.appendChild(el('rect', { x: jx, y: jy, width: 24, height: 20, rx: 2, class: 'socket', fill: color }));
    g.appendChild(el('rect', { x: jx + 8, y: jy, width: 8, height: 4, rx: 1, class: 'sock-notch' }));
    g.appendChild(el('rect', { x: jx, y: jy + 14, width: 24, height: 6, rx: 1, class: 'boot' }));
  }

  const nx = px + (l.virtual ? VNAME_X : NAME_X);
  g.appendChild(el('text', { x: nx, y: top + 23, class: 'dev' }, l.dev));
  g.appendChild(el('text', { x: nx, y: top + 40, class: 'sub' }, l.ip || '无 IP'));
  g.appendChild(el('text', { x: px + RATE_X, y: top + 23, class: 'rate' },
    l.rate ? '↓ ' + fmtRate(l.rate.rx_bps) : '↓ --'));
  g.appendChild(el('text', { x: px + RATE_X, y: top + 40, class: 'rate' },
    l.rate ? '↑ ' + fmtRate(l.rate.tx_bps) : '↑ --'));
  if (l.escorted) {
    g.appendChild(el('text', { x: px + MARK_X, y: cy + 4, class: 'escort-tag', 'text-anchor': 'end' }, '🎮护航'));
  } else if (l.virtual) {
    g.appendChild(el('text', { x: px + MARK_X, y: cy + 4, class: 'virt', 'text-anchor': 'end' }, '虚拟口'));
  }
  for (let i = 0; i < 5; i++) {
    const c = el('rect', {
      x: px + LED_X + i * 20, y: cy - 5, width: 16, height: 10, rx: 2, class: 'seg ' + l.display[i],
    });
    c.appendChild(el('title', null, LAYERS[i] + '：' + l.detail[i]));
    g.appendChild(c);
  }
  if (flash) {
    g.appendChild(el('rect', {
      x: px + 2, y: top + 1, width: W.line - 4, height: ROW_H - 2, class: 'flash', fill: color,
    }));
  }
  return g;
}

function acctNode(box, l) {
  const g = el('g', { class: 'node acct' + (l.virtual ? ' virtual' : '') });
  const cy = box.y + box.h / 2;
  g.appendChild(el('rect', { x: box.x, y: box.y, width: box.w, height: box.h, rx: 3, class: 'plate' }));
  bevel(g, box, 4);
  g.appendChild(el('circle', { cx: box.x + 11, cy, r: 3.6, class: 'hole', fill: cableColor(l.dev) }));
  const cx = box.x + box.w / 2 + 7;
  if (l.pool_acct && l.pool_acct.id) {
    g.appendChild(el('text', {
      x: cx, y: cy - 1, class: 'acctletter compact', 'text-anchor': 'middle',
    }, l.acct || '?'));
    g.appendChild(el('text', {
      x: cx, y: cy + 14, class: 'acctpid', 'text-anchor': 'middle',
    }, l.pool_acct.id));
    if (l.pool_acct.others > 0) {
      const dot = el('circle', { cx: box.x + box.w - 8, cy: box.y + 8, r: 3.2, class: 'acctwarn' });
      dot.appendChild(el('title', null, `号主当前有 ${l.pool_acct.others} 台设备在线`));
      g.appendChild(dot);
    }
    g.appendChild(el('title', null, `${l.pool_acct.id} · ${l.pool_acct.user}（总${l.pool_acct.total} 他人${l.pool_acct.others}）`));
  } else {
    g.appendChild(el('text', {
      x: cx, y: cy + 8, class: 'acctletter', 'text-anchor': 'middle',
    }, l.acct || '?'));
  }
  return g;
}

function tapParent(l, byDev) {
  return (l.virtual && l.parent && byDev[l.parent]) ? l.parent : null;
}

function drawTree(s) {
  const svg = document.getElementById('tree');
  while (svg.firstChild) svg.removeChild(svg.firstChild);

  if (!s.ok || !s.lines || !s.lines.length) {
    svg.setAttribute('viewBox', `0 0 ${WIDTH} 72`);
    svg.appendChild(el('text', { x: 24, y: 42, class: 'empty' },
      s.ok ? '没有线路' : '线路清单读取失败'));
    return;
  }

  const changed = new Set();
  const alive = new Set();
  for (const l of s.lines) {
    const key = l.display.join('');
    alive.add(l.dev);
    if (prevLayers[l.dev] !== undefined && prevLayers[l.dev] !== key) changed.add(l.dev);
    prevLayers[l.dev] = key;
  }
  for (const d of Object.keys(prevLayers)) if (!alive.has(d)) delete prevLayers[d];

  const byDev = {};
  for (const l of s.lines) byDev[l.dev] = l;

  let y = PAD_TOP;
  const groups = [];
  const cyOf = {};
  const seps = [];
  for (const g of s.tree) {
    const rows = [];
    for (const dev of g.lines) {
      rows.push({ line: byDev[dev], top: y, cy: y + ROW_H / 2 });
      cyOf[dev] = y + ROW_H / 2;
      y += ROW_H;
      if (dev !== g.lines[g.lines.length - 1]) seps.push(y);
    }
    groups.push({ g, rows, cy: (rows[0].cy + rows[rows.length - 1].cy) / 2 });
    y += GROUP_GAP;
  }
  const height = y - GROUP_GAP + PAD_BOTTOM;
  const first = groups[0].rows[0];
  const lg = groups[groups.length - 1];
  const lastRow = lg.rows[lg.rows.length - 1];
  const rootCy = (first.cy + lastRow.cy) / 2;

  svg.setAttribute('viewBox', `0 0 ${WIDTH} ${height}`);

  // 光学柔光滤镜定义（给在线跳线与光束提供克制的硬件辉光）
  const defs = el('defs');
  const flt = el('filter', { id: 'optic-glow', x: '-20%', y: '-40%', width: '140%', height: '180%' });
  flt.appendChild(el('feGaussianBlur', { stdDeviation: '3.2', result: 'blur' }));
  const mrg = el('feMerge');
  mrg.appendChild(el('feMergeNode', { in: 'blur' }));
  mrg.appendChild(el('feMergeNode', { in: 'SourceGraphic' }));
  flt.appendChild(mrg);
  defs.appendChild(flt);
  svg.appendChild(defs);

  const chassis = el('g');
  const edges = el('g');
  const nodes = el('g');
  svg.appendChild(chassis);
  svg.appendChild(edges);
  svg.appendChild(nodes);

  // 软路由是一台机器：所有接口都是它的端口行
  const panelTop = first.top - HEADER_H;
  chassis.appendChild(routerPanel({
    x: X.line, y: panelTop, w: W.line,
    h: (lastRow.top + ROW_H + 10) - panelTop,
  }, s.lines, seps));

  const rootBox = { x: X.root, y: rootCy - 28, w: W.root, h: 56 };
  nodes.appendChild(rootNode(rootBox));

  for (const grp of groups) {
    const wallBox = { x: X.wall, y: grp.cy - 31, w: W.wall, h: 62 };
    const trunk = grp.rows.filter(r => !tapParent(r.line, byDev));
    const n = trunk.length;

    trunk.forEach((r, i) => {
      const off = (i - (n - 1) / 2) * 6;
      edges.appendChild(cable(rootBox.x + rootBox.w, rootCy + off, wallBox.x + 41, grp.cy,
        cableMainColor(r.line.dev), edgeState(r.line.state), r.line.rate, 1, r.line.dev));
    });
    nodes.appendChild(wallNode(wallBox, grp.g));

    grp.rows.forEach((r) => {
      const l = r.line;
      const color = cableColor(l.dev);
      const mainColor = cableMainColor(l.dev);
      const state = edgeState(l.state);
      const sx = X.line + SOCK;
      const tp = tapParent(l, byDev);
      if (tp) {
        edges.appendChild(tapPath(sx, cyOf[tp], r.cy, color, mainColor, state, l.dev));
      } else {
        const off = (trunk.indexOf(r) - (n - 1) / 2) * 6;
        edges.appendChild(cable(wallBox.x + wallBox.w, grp.cy + off, sx, r.cy,
          mainColor, state, l.rate, 1, l.dev));
      }
      const acctBox = { x: X.acct, y: r.cy - 22, w: W.acct, h: 44 };
      edges.appendChild(link(X.line + W.line, r.cy, acctBox.x + 11, r.cy,
        color, mainColor, state, l.virtual ? 0.65 : 1, l.dev));
      nodes.appendChild(rowNode(r, l, changed.has(l.dev), l.dev === selected));
      nodes.appendChild(acctNode(acctBox, l));
    });
  }
}

function drawReadout(s) {
  const box = document.getElementById('readout');
  const plate = document.getElementById('nameplate');
  box.textContent = '';
  if (!s.ok) {
    plate.className = 'nameplate bad';
    return;
  }
  const sm = s.summary;
  plate.className = 'nameplate ' + (sm.bad ? 'bad' : (sm.unknown ? 'warn' : 'ok'));

  let rx = 0, tx = 0, hasRate = false;
  for (const l of s.lines) {
    if (l.rate) { rx += l.rate.rx_bps; tx += l.rate.tx_bps; hasRate = true; }
  }
  const r = s.router || {};
  const sw = s.switch || {};
  const pool = s.pool;
  let eighthCell;
  if (pool && pool.summary) {
    const accts = pool.accounts || [];
    const cleanIdle = accts.filter(a => a.status === 'idle' && (a.others == null || a.others <= 0)).length;
    const busyIdle = accts.filter(a => a.status === 'idle' && a.others > 0).length;
    const subParts = [];
    if (busyIdle) subParts.push(`避让 ${busyIdle}`);
    if (pool.summary.cooldown) subParts.push(`冷却 ${pool.summary.cooldown}`);
    subParts.push(`已归档 ${pool.summary.retired || 0}`);
    eighthCell = {
      k: '账号池',
      v: `${pool.summary.active} 用 / ${cleanIdle} 热备`,
      cls: cleanIdle === 0 ? 'bad' : (cleanIdle <= 1 ? 'warn' : 'ok'),
      s: subParts.join(' · '),
    };
  } else {
    eighthCell = { k: '交换机 VLAN', v: sw.enable_vlan == null ? '未知' : (sw.enable_vlan ? '开' : '关') };
  }
  const items = [
    { k: '总下行', v: hasRate ? fmtRate(rx) : '--' },
    { k: '总上行', v: hasRate ? fmtRate(tx) : '--' },
    { k: '在线线路', v: `${sm.online} / ${sm.total}`,
      cls: sm.bad ? 'bad' : (sm.unknown ? 'warn' : 'ok') },
    { k: '异常', v: String(sm.bad), cls: sm.bad ? 'bad' : 'ok',
      s: sm.unknown ? `另有 ${sm.unknown} 条待确认` : '无' },
    { k: 'ECMP', v: `${sm.ecmp} 路`, s: sm.escort ? '护航线独占中' : '等权分流' },
    { k: '守护进程', v: r.guard_alive ? '存活' : '已死', cls: r.guard_alive ? 'ok' : 'bad',
      s: r.guard_pid ? `pid ${r.guard_pid}` : '' },
    { k: '路由器', v: r.uptime_sec != null ? fmtUptime(r.uptime_sec) : '--', s: '已运行' },
    eighthCell,
  ];
  for (const it of items) {
    const cell = div('cell' + (it.cls ? ' ' + it.cls : ''));
    const v = div('v', it.v);
    if (prevVals[it.k] !== undefined && prevVals[it.k] !== it.v) v.classList.add('changed');
    prevVals[it.k] = it.v;
    cell.appendChild(div('k', it.k));
    cell.appendChild(v);
    if (it.s) cell.appendChild(div('s', it.s));
    box.appendChild(cell);
  }
}

function fmtClock(ts) {
  if (!ts || ts <= 0) return '未体检';
  const d = new Date(ts * 1000);
  const p = n => String(n).padStart(2, '0');
  return `${p(d.getHours())}:${p(d.getMinutes())}:${p(d.getSeconds())}`;
}

function btn(text, cls, onClick, disabled) {
  const b = document.createElement('button');
  b.type = 'button';
  b.textContent = text;
  if (cls) b.className = cls;
  if (disabled) b.disabled = true;
  if (onClick) b.addEventListener('click', onClick);
  return b;
}

function showPoolFeedback(kind, msg) {
  const box = document.getElementById('pool-feedback');
  const txt = document.getElementById('pool-feedback-msg');
  if (!box || !txt) return;
  box.className = 'pool-feedback ' + kind;
  txt.textContent = msg;
}

function applyFreshPool(fresh) {
  if (!fresh || !lastState) return;
  lastState.pool = fresh;
  const byDev = {};
  for (const a of (fresh.accounts || [])) {
    if (a.status === 'active' && a.dev && a.dev !== '-') byDev[a.dev] = a;
  }
  for (const l of (lastState.lines || [])) {
    l.pool_acct = byDev[l.dev] || null;
  }
}

async function loadRetired() {
  const wrap = document.getElementById('pool-retired-list');
  if (!wrap) return;
  wrap.textContent = '正在读取已归档账号…';
  try {
    const r = await fetch('/api/pool/retired', { cache: 'no-store' }).then(x => x.json());
    wrap.textContent = '';
    if (!r.ok) {
      wrap.textContent = '读取归档失败：' + (r.error || '未知错误');
      return;
    }
    const items = r.retired || [];
    if (!items.length) {
      wrap.textContent = '当前没有已移出归档的账号';
      return;
    }
    const tbl = document.createElement('table');
    tbl.className = 'pool-table';
    tbl.innerHTML = '<thead><tr><th>ID</th><th>学号</th><th>移出时间</th><th>原因</th><th>备注</th><th>操作</th></tr></thead>';
    const tb = document.createElement('tbody');
    for (const it of items) {
      const tr = document.createElement('tr');
      const tdId = document.createElement('td'); tdId.className = 'pool-id'; tdId.textContent = it.id;
      const tdU = document.createElement('td'); tdU.className = 'pool-user'; tdU.textContent = it.user;
      const tdT = document.createElement('td'); tdT.textContent = it.retired_at || '--';
      const tdR = document.createElement('td'); tdR.className = 'pool-reason'; tdR.textContent = it.reason || '--'; tdR.title = it.reason || '';
      const tdN = document.createElement('td'); tdN.textContent = it.note || '--';
      const tdOp = document.createElement('td');
      const ops = div('pool-ops');
      ops.appendChild(btn('恢复入池', 'btn-sm', () => {
        runPoolAction({ action: 'restore', id: it.id }, `正在将 ${it.id}（${it.user}）恢复回活跃账号池…`);
      }, poolBusy));
      tdOp.appendChild(ops);
      tr.append(tdId, tdU, tdT, tdR, tdN, tdOp);
      tb.appendChild(tr);
    }
    tbl.appendChild(tb);
    wrap.appendChild(tbl);
  } catch (e) {
    wrap.textContent = '读取归档失败：' + e;
  }
}

async function runPoolAction(payload, busyMsg) {
  if (poolBusy) return;
  poolBusy = true;
  lastDetailSig = null;
  lastPoolSig = null;
  showPoolFeedback('busy', busyMsg || '正在执行账号池操作…');
  if (lastState) render(lastState, lastHist);

  try {
    const resp = await fetch('/api/pool/action', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload),
    });
    const res = await resp.json();
    if (res.pool) applyFreshPool(res.pool);
    const kind = res.ok ? 'ok' : ((res.output || '').includes('POOL_RETIRED') || (res.output || '').includes('POOL_BUSY') ? 'warn' : 'bad');
    showPoolFeedback(kind, res.message || (res.ok ? '操作成功' : '操作失败'));
    if (retiredOpen && ['remove', 'restore', 'check', 'swap', 'reauth'].includes(payload.action)) {
      loadRetired();
    }
  } catch (e) {
    showPoolFeedback('bad', '请求失败：' + e);
  } finally {
    poolBusy = false;
    lastSig = null;
    lastDetailSig = null;
    lastPoolSig = null;
    if (lastState) render(lastState, lastHist);
    setTimeout(tick, 1800);
  }
}

function drawDetail(s) {
  const dev = document.getElementById('detail-dev');
  const body = document.getElementById('detail-body');
  const l = (selected && s.lines) ? s.lines.find(x => x.dev === selected) : null;
  const idleAccts = (s.pool && s.pool.accounts) ? s.pool.accounts.filter(a => a.status === 'idle') : [];

  // 若用户正在操作本区下拉框，本轮跳过重建避免菜单闪退
  if (body.contains(document.activeElement) && document.activeElement.tagName === 'SELECT') return;

  const dSig = JSON.stringify([s.ok, selected, l, poolBusy, idleAccts.map(a => [a.id, a.others])]);
  if (dSig === lastDetailSig) return;
  lastDetailSig = dSig;

  if (!l) {
    dev.textContent = '';
    body.className = 'empty';
    body.textContent = s.ok ? '点击软路由面板里的任意一行查看明细与快捷操作' : '线路清单读取失败';
    return;
  }
  dev.textContent = l.dev;
  body.className = '';
  body.textContent = '';

  const pa = l.pool_acct;
  const poolDesc = pa
    ? `${pa.id} · ${pa.user}（总 ${pa.total} / 他人 ${pa.others}）`
    : (l.is_pool ? '池线（当前未绑定活跃账号）' : `${l.acct || '--'} · 主力死保（不走账号池）`);

  const dl = document.createElement('dl');
  dl.className = 'kv';
  const pairs = [
    ['账号', l.acct || '--'],
    ['账号池', poolDesc],
    ['类型', l.virtual
      ? `虚拟口（${l.kind || '虚拟'}，建在 ${l.parent || '未知'} 上）`
      : '物理口'],
    ['墙口', l.wall.label + (l.wall.note ? `（${l.wall.note}）` : '')],
    ['IP', l.ip || '无'],
    ['网关', l.gw || '--'],
    ['MAC', l.mac || '--'],
    ['实时速率', l.rate ? `↓ ${fmtRate(l.rate.rx_bps)}　↑ ${fmtRate(l.rate.tx_bps)}` : '--'],
    ['累计流量', `收 ${fmtBytes(l.rx_bytes)}　发 ${fmtBytes(l.tx_bytes)}`],
    ['错包/丢包', `错 ${num(l.rx_errors)}/${num(l.tx_errors)}　丢 ${num(l.rx_dropped)}/${num(l.tx_dropped)}`],
    ['认证', l.auth_code == null ? '未测'
      : `HTTP ${l.auth_code}` + (l.auth_ms != null ? ` · ${l.auth_ms.toFixed(0)} ms` : '')],
    ['守护判定', l.checkp || '--'],
    ['路由', l.escorted ? '🎮 游戏护航独占（主力 PC 专享，已移出全屋 ECMP）'
      : (l.in_ecmp ? (l.excluded ? '在 nexthop 中但已排除' : '在默认路由 nexthop 中')
      : '不在默认路由 nexthop 里')],
  ];
  for (const [k, v] of pairs) {
    const dt = document.createElement('dt');
    dt.textContent = k;
    const dd = document.createElement('dd');
    dd.textContent = v;
    dl.appendChild(dt);
    dl.appendChild(dd);
  }

  const wrap = div('layers');
  for (let i = 0; i < 5; i++) {
    const row = div('layer ' + l.display[i]);
    row.appendChild(span('seg'));
    row.appendChild(span('nm', LAYERS[i]));
    row.appendChild(span('tx', l.detail[i]));
    wrap.appendChild(row);
  }

  body.appendChild(dl);
  body.appendChild(wrap);

  if (s.pool) {
    if (l.is_pool) {
      const bar = div('line-actions');
      const meta = div('line-actions-meta');
      meta.appendChild(span('', `本线账号池控制 · ${l.dev}` + (pa ? `（当前 ${pa.id}）` : '（未绑定）')));
      bar.appendChild(meta);

      const btns = div('line-actions-btns');
      if (pa) {
        btns.appendChild(btn('体检设备数', '', () => {
          runPoolAction({ action: 'check', target: pa.id }, `正在只读查询 ${pa.id}（${pa.user}）在线设备数…`);
        }, poolBusy));
      }
      btns.appendChild(btn('安全重连', '', () => {
        runPoolAction({ action: 'reauth', dev: l.dev }, `正在复查并安全重连 ${l.dev}…`);
      }, poolBusy || !pa));

      const sel = document.createElement('select');
      sel.className = 'swap-select';
      sel.disabled = poolBusy;
      const optAuto = document.createElement('option');
      optAuto.value = '';
      optAuto.textContent = '自动选最干净热备';
      sel.appendChild(optAuto);
      for (const a of idleAccts) {
        const o = document.createElement('option');
        o.value = a.id;
        const tail = a.user ? a.user.slice(-4) : '';
        const oth = a.others >= 0 ? `他${a.others}` : '未检';
        o.textContent = `${a.id} · ${tail}（${oth}）`;
        sel.appendChild(o);
      }
      if (swapChoice[l.dev] && idleAccts.some(a => a.id === swapChoice[l.dev])) {
        sel.value = swapChoice[l.dev];
      }
      sel.addEventListener('change', () => { swapChoice[l.dev] = sel.value; });
      btns.appendChild(sel);

      btns.appendChild(btn('换备用号', 'btn-primary', () => {
        const target = sel.value;
        const desc = target ? `将 ${l.dev} 切换至 ${target}` : `为 ${l.dev} 自动换下一个干净备用号`;
        runPoolAction({ action: 'swap', dev: l.dev, target }, `正在${desc}并认证…`);
      }, poolBusy));

      bar.appendChild(btns);
      body.appendChild(bar);
    } else {
      const bar = div('line-actions locked',
        `主力死保线（账号 ${l.acct || 'A/B'} 由守护进程永久保活，已锁定禁止账号池操作）`);
      body.appendChild(bar);
    }
  }
}

function startDrag(a, cardEl, e) {
  if (poolBusy || a.status !== 'idle') {
    e.preventDefault();
    return;
  }
  draggingId = a.id;
  draggingAcct = a;
  cardEl.classList.add('dragging');
  const zones = document.getElementById('pool-zones');
  if (zones) zones.classList.add('is-dragging');
  if (e.dataTransfer) {
    e.dataTransfer.effectAllowed = 'move';
    e.dataTransfer.setData('text/plain', a.id);
  }
}

function endDrag(cardEl) {
  draggingId = null;
  draggingAcct = null;
  if (cardEl) cardEl.classList.remove('dragging');
  const zones = document.getElementById('pool-zones');
  if (zones) {
    zones.classList.remove('is-dragging');
    zones.querySelectorAll('.slot-card.drop-over').forEach(n => n.classList.remove('drop-over', 'drop-warn'));
  }
  lastPoolSig = null;
  if (lastState) drawPool(lastState);
}

function makeSlotCard(line, pa) {
  const isBad = !pa || line.state === 'bad' || line.excluded;
  const isWarn = !isBad && pa && pa.others > 0;
  const card = div('slot-card'
    + (isBad ? ' is-bad' : (isWarn ? ' is-warn' : ''))
    + (line.dev === selected ? ' is-selected' : ''));
  card.setAttribute('data-slot-dev', line.dev);

  // 顶部：线路色块徽章 + 状态灯
  const top = div('card-top');
  const devBtn = document.createElement('button');
  devBtn.type = 'button';
  devBtn.className = 'slot-dev';
  devBtn.title = `点击在上方明细面板查看 ${line.dev}`;
  const chip = span('slot-chip');
  chip.style.setProperty('--c', cableColor(line.dev));
  devBtn.appendChild(chip);
  devBtn.appendChild(document.createTextNode(line.dev));
  devBtn.addEventListener('click', () => {
    selected = line.dev;
    lastSig = null;
    lastDetailSig = null;
    lastPoolSig = null;
    if (lastState) render(lastState, lastHist);
    document.getElementById('detail').scrollIntoView({ behavior: 'smooth', block: 'nearest' });
  });
  top.appendChild(devBtn);

  let pillCls = 'active', pillTxt = '在用';
  if (!pa) {
    pillCls = 'cooldown';
    pillTxt = line.excluded ? '空槽 · 已排除' : '空槽 · 待换号';
  } else if (line.state === 'bad' || line.excluded) {
    pillCls = 'cooldown';
    pillTxt = '异常 / 待处理';
  } else if (pa.others > 0) {
    pillCls = 'warn';
    pillTxt = `他人 ${pa.others} 台`;
  }
  const pill = span('pool-pill ' + pillCls);
  pill.appendChild(document.createElement('i'));
  pill.appendChild(document.createTextNode(pillTxt));
  top.appendChild(pill);
  card.appendChild(top);

  // 中部：绑定账号与设备数
  const body = div('card-body');
  const acctWrap = div('card-acct');
  if (pa) {
    acctWrap.appendChild(span('pool-id', pa.id));
    acctWrap.appendChild(span('pool-user', pa.user));
  } else {
    acctWrap.appendChild(span('pool-id', '未绑定'));
    acctWrap.appendChild(span('pool-user', '拖入下方热备即可上线'));
  }
  body.appendChild(acctWrap);
  if (pa && pa.total >= 0 && pa.others >= 0) {
    const ours = Math.max(0, pa.total - pa.others);
    body.appendChild(span('card-cnt', `总${pa.total} · 己${ours} · 他${pa.others}`));
  }
  card.appendChild(body);

  // 元信息
  const metaTxt = pa
    ? `${fmtClock(pa.last_check)} · ${pa.reason || ''}` + (pa.note ? ` [${pa.note}]` : '')
    : `${line.ip || '无 IP'} · 拖拽下方备用卡到此槽位松手即可替换`;
  const meta = div('card-meta', metaTxt);
  meta.title = metaTxt;
  card.appendChild(meta);

  // 底部精简快捷操作
  const ops = div('card-ops');
  if (pa) {
    ops.appendChild(btn('体检', 'btn-xs', () => {
      runPoolAction({ action: 'check', target: pa.id }, `正在只读体检 ${pa.id}（${pa.user}）…`);
    }, poolBusy));
    ops.appendChild(btn('安全重连', 'btn-xs', () => {
      runPoolAction({ action: 'reauth', dev: line.dev }, `正在复查并安全重连 ${line.dev}…`);
    }, poolBusy));
    ops.appendChild(btn('换号移出', 'btn-xs btn-danger', () => {
      if (!confirm(`确定先为 ${line.dev} 换上其他干净备用号，再将 ${pa.id}（${pa.user}）移出活跃池并归档吗？`)) return;
      runPoolAction({ action: 'remove', id: pa.id, mode: 'swap' },
        `正在为 ${line.dev} 换号并将 ${pa.id} 移出归档…`);
    }, poolBusy));
  } else {
    ops.appendChild(btn('自动补号', 'btn-xs btn-primary', () => {
      runPoolAction({ action: 'swap', dev: line.dev, target: '' }, `正在为 ${line.dev} 自动换入最干净热备…`);
    }, poolBusy));
  }
  card.appendChild(ops);

  // 拖拽悬浮高亮遮罩
  const mask = div('slot-drop-mask', '');
  card.appendChild(mask);

  // 拖放事件（Drop Target）
  card.addEventListener('dragover', (e) => {
    if (!draggingId || poolBusy) return;
    e.preventDefault();
    if (e.dataTransfer) e.dataTransfer.dropEffect = 'move';
    const isBusySpare = draggingAcct && draggingAcct.others > 0;
    card.classList.add('drop-over');
    card.classList.toggle('drop-warn', !!isBusySpare);
    const tail = draggingAcct && draggingAcct.user ? draggingAcct.user.slice(-4) : '';
    const oldTxt = pa ? `${pa.id} → ` : '';
    mask.textContent = isBusySpare
      ? `⚠ 松开将 ${line.dev} 替换为 ${draggingId}（${tail}·他人${draggingAcct.others}台）`
      : `松开替换 ${line.dev}（${oldTxt}${draggingId} · ${tail}）`;
  });
  card.addEventListener('dragleave', (e) => {
    if (!card.contains(e.relatedTarget)) {
      card.classList.remove('drop-over', 'drop-warn');
    }
  });
  card.addEventListener('drop', (e) => {
    e.preventDefault();
    card.classList.remove('drop-over', 'drop-warn');
    const targetId = draggingId || (e.dataTransfer ? e.dataTransfer.getData('text/plain') : '');
    const draggedInfo = draggingAcct;
    endDrag(null);
    if (!targetId || poolBusy) return;
    const oldTxt = pa ? `${pa.id} → ` : '';
    const tail = draggedInfo && draggedInfo.user ? `（${draggedInfo.user}）` : '';
    runPoolAction(
      { action: 'swap', dev: line.dev, target: targetId },
      `正在将 ${line.dev} 平滑替换为 ${oldTxt}${targetId}${tail}…`
    );
  });

  return card;
}

function makeSpareCard(a) {
  const isCooldown = a.status === 'cooldown';
  const isWarn = !isCooldown && a.others > 0;
  const canDrag = !isCooldown && !poolBusy;
  const card = div('spare-card'
    + (canDrag ? ' draggable' : '')
    + (isCooldown ? ' is-cooldown' : (isWarn ? ' is-warn' : '')));
  if (canDrag) {
    card.draggable = true;
    card.addEventListener('dragstart', (e) => startDrag(a, card, e));
    card.addEventListener('dragend', () => endDrag(card));
  }

  const top = div('card-top');
  const idWrap = div('spare-id-wrap');
  if (canDrag) idWrap.appendChild(span('drag-grip', '⋮⋮'));
  idWrap.appendChild(span('pool-id', a.id));
  top.appendChild(idWrap);

  let pillCls = 'idle', pillTxt = '干净热备';
  if (isCooldown) {
    pillCls = 'cooldown';
    pillTxt = `冷却 ${a.cooldown_left || 0}s`;
  } else if (isWarn) {
    pillCls = 'warn';
    pillTxt = `他人 ${a.others} 台`;
  }
  const pill = span('pool-pill ' + pillCls);
  pill.appendChild(document.createElement('i'));
  pill.appendChild(document.createTextNode(pillTxt));
  top.appendChild(pill);
  card.appendChild(top);

  const body = div('card-body');
  body.appendChild(span('pool-user', a.user));
  if (a.total >= 0 && a.others >= 0) {
    const ours = Math.max(0, a.total - a.others);
    body.appendChild(span('card-cnt', `总${a.total} · 己${ours} · 他${a.others}`));
  } else {
    body.appendChild(span('card-cnt', '未体检'));
  }
  card.appendChild(body);

  const metaTxt = `${fmtClock(a.last_check)} · ${a.reason || ''}` + (a.note ? ` [${a.note}]` : '');
  const meta = div('card-meta', metaTxt);
  meta.title = metaTxt;
  card.appendChild(meta);

  const ops = div('card-ops');
  ops.appendChild(btn('体检', 'btn-xs', () => {
    runPoolAction({ action: 'check', target: a.id }, `正在只读体检 ${a.id}（${a.user}）…`);
  }, poolBusy));
  if (isCooldown) {
    ops.appendChild(btn('复查解锁', 'btn-xs', () => {
      runPoolAction({ action: 'release', target: a.id }, `正在复查并解锁 ${a.id}…`);
    }, poolBusy));
  }
  ops.appendChild(btn('移出', 'btn-xs btn-danger', () => {
    if (!confirm(`确定将 ${a.id}（${a.user}）移出活跃池并归档吗？（可随时恢复）`)) return;
    runPoolAction({ action: 'remove', id: a.id }, `正在将 ${a.id} 移出活跃池并归档…`);
  }, poolBusy));
  card.appendChild(ops);

  return card;
}

function drawPool(s) {
  const sec = document.getElementById('pool');
  if (!sec) return;
  const pool = s.pool;
  if (!pool) {
    sec.classList.add('hidden');
    return;
  }
  sec.classList.remove('hidden');

  // 拖拽进行中绝不重建 DOM，防止浏览器中断当前拖放手势
  if (draggingId) return;

  const poolLines = (s.lines || []).filter(l => l.is_pool)
    .sort((a, b) => String(a.dev).localeCompare(String(b.dev)));
  const pSig = JSON.stringify([pool, poolBusy, selected,
    poolLines.map(l => [l.dev, l.state, l.excluded, l.ip, l.pool_acct ? l.pool_acct.id : null])]);
  if (pSig === lastPoolSig) return;
  lastPoolSig = pSig;

  const sm = pool.summary || {};
  const accts = pool.accounts || [];
  const cleanSpares = accts.filter(a => a.status === 'idle' && (a.others == null || a.others <= 0))
    .sort((a, b) => String(a.id).localeCompare(String(b.id)));
  const standbySpares = accts.filter(a => a.status === 'cooldown' || (a.status === 'idle' && a.others > 0))
    .sort((a, b) => String(a.id).localeCompare(String(b.id)));

  document.getElementById('pool-hint').textContent =
    `活跃 ${accts.length} 个（在用 ${sm.active || 0} · 干净热备 ${cleanSpares.length}`
    + (standbySpares.length ? ` · 闲置避让 ${standbySpares.length}` : '')
    + ` · 已归档 ${sm.retired || 0}）· 拖动下方热备卡到上方在用槽位松手即可替换`;

  const btnAuto = document.getElementById('mode-auto');
  const btnManual = document.getElementById('mode-manual');
  const isAuto = !!pool.auto_swap;
  btnAuto.className = 'mode-btn' + (isAuto ? ' active-auto' : '');
  btnManual.className = 'mode-btn' + (!isAuto ? ' active-manual' : '');
  btnAuto.disabled = poolBusy;
  btnManual.disabled = poolBusy;

  const badges = document.getElementById('pool-badges');
  badges.textContent = '';
  if (isAuto && pool.proactive_yield) {
    const mins = Math.max(1, Math.round((pool.patrol_interval || 300) / 60));
    badges.appendChild(span('pool-badge ok', `每 ${mins} 分巡检主动让位`));
  } else if (!isAuto) {
    badges.appendChild(span('pool-badge warn', '手动接管：掉线/被顶时等待拖入换号'));
  }
  badges.appendChild(span('pool-badge ' + (pool.auto_evict ? 'ok' : ''),
    pool.auto_evict ? `他人 ≥ ${pool.evict_threshold || 2} 台直接移出` : '满员冷却避让'));
  badges.appendChild(span('pool-badge ' + (cleanSpares.length <= 1 ? 'warn' : ''),
    `纯干净热备：${cleanSpares.length} 个`));

  document.getElementById('pool-check-all').disabled = poolBusy;
  document.getElementById('pool-add-toggle').disabled = poolBusy;
  document.getElementById('pool-retired-toggle').textContent = `已归档 (${sm.retired || 0})`;

  const zones = document.getElementById('pool-zones');
  zones.textContent = '';

  // 分区 1：在用槽位池（Drop Targets）
  const zActive = div('pool-zone z-active');
  const hActive = div('pool-zone-head');
  const tActive = div('pool-zone-title');
  tActive.appendChild(document.createElement('i'));
  tActive.appendChild(document.createTextNode('在用槽位'));
  tActive.appendChild(span('cnt', `${poolLines.filter(l => l.pool_acct).length} / ${poolLines.length}`));
  hActive.appendChild(tActive);
  hActive.appendChild(span('pool-zone-tip', '将下方备用卡拖到任意槽位卡片上，高亮后松手即平滑替换'));
  zActive.appendChild(hActive);

  if (poolLines.length) {
    const gActive = div('pool-grid');
    for (const l of poolLines) gActive.appendChild(makeSlotCard(l, l.pool_acct));
    zActive.appendChild(gActive);
  } else {
    zActive.appendChild(div('pool-empty', '当前没有非 A/B 账号池线路'));
  }
  zones.appendChild(zActive);

  // 分区 2：干净热备池（Draggable）
  const zClean = div('pool-zone z-clean');
  const hClean = div('pool-zone-head');
  const tClean = div('pool-zone-title');
  tClean.appendChild(document.createElement('i'));
  tClean.appendChild(document.createTextNode('干净热备'));
  tClean.appendChild(span('cnt', `${cleanSpares.length} 个`));
  hClean.appendChild(tClean);
  hClean.appendChild(span('pool-zone-tip', '他人在线 = 0，按住卡片直接拖到上方槽位'));
  zClean.appendChild(hClean);

  if (cleanSpares.length) {
    const gClean = div('pool-grid spares');
    for (const a of cleanSpares) gClean.appendChild(makeSpareCard(a));
    zClean.appendChild(gClean);
  } else {
    zClean.appendChild(div('pool-empty', '暂无干净热备，点击右上角「+ 新增账号」补充备用号'));
  }
  zones.appendChild(zClean);

  // 分区 3：闲置避让 / 冷却池
  const zStandby = div('pool-zone z-standby');
  const hStandby = div('pool-zone-head');
  const tStandby = div('pool-zone-title');
  tStandby.appendChild(document.createElement('i'));
  tStandby.appendChild(document.createTextNode('闲置避让 / 冷却'));
  tStandby.appendChild(span('cnt', `${standbySpares.length} 个`));
  hStandby.appendChild(tStandby);
  hStandby.appendChild(span('pool-zone-tip', '号主当前有 1 台在线或查询冷却中；自动换号默认跳过，必要时仍可手动拖入'));
  zStandby.appendChild(hStandby);

  if (standbySpares.length) {
    const gStandby = div('pool-grid spares');
    for (const a of standbySpares) gStandby.appendChild(makeSpareCard(a));
    zStandby.appendChild(gStandby);
  } else {
    zStandby.appendChild(div('pool-empty', '当前没有处于避让或冷却中的账号'));
  }
  zones.appendChild(zStandby);
}

function drawTimeline(h, s) {
  const box = document.getElementById('tl');
  box.textContent = '';
  if (!h || !h.times || !h.times.length) {
    box.textContent = '暂无历史数据';
    return;
  }
  const virt = new Set((s.lines || []).filter(l => l.virtual).map(l => l.dev));
  for (const dev of Object.keys(h.devices).sort()) {
    const row = div('tl-row' + (virt.has(dev) ? ' virtual' : ''));
    row.style.setProperty('--c', cableColor(dev));
    row.appendChild(span('tl-chip'));
    row.appendChild(span('tl-name', dev));
    const cells = div('tl-cells');
    const seq = h.devices[dev];
    for (let i = 0; i < h.times.length; i++) {
      const v = seq[i];
      const c = div('tl-c ' + (!v ? 'none'
        : (v.indexOf('R') >= 0 ? 'bad' : (v.indexOf('?') >= 0 ? 'unknown' : (v.indexOf('E') >= 0 ? 'escort' : 'ok')))));
      c.title = h.times[i].slice(11) + '　' + expandLayers(v);
      cells.appendChild(c);
    }
    row.appendChild(cells);
    box.appendChild(row);
  }
  const lg = div('tl-legend');
  lg.innerHTML = '<span><i style="background:var(--tl-ok)"></i>五层全通（左侧色块按所属墙口配色）</span>'
    + '<span><i style="background:var(--escort)"></i>游戏护航独占</span>'
    + '<span><i style="background:var(--bad)"></i>有层故障</span>'
    + '<span><i style="background:var(--unknown)"></i>有待确认</span>'
    + '<span><i style="border:1px dashed var(--seam-strong)"></i>该次无记录</span>';
  box.appendChild(lg);
}

function drawSwitch(s) {
  const box = document.getElementById('swpanel');
  const info = document.getElementById('sw-info');
  box.textContent = '';
  const ports = (s.switch && s.switch.ports) || [];
  if (!ports.length) {
    box.textContent = (s.switch && s.switch.known === false) ? '读不到网口状态' : '无网口数据';
    info.textContent = '';
    return;
  }

  const byPort = {};
  for (const l of (s.lines || [])) {
    const p = l.wall && l.wall.port;
    if (p != null) (byPort[p] = byPort[p] || []).push(l);
  }
  const isInternal = p => p.cpu || (p.label || '').indexOf('内部') >= 0;
  const internal = ports.filter(isInternal).length;
  const vlanStr = s.switch && s.switch.enable_vlan != null
    ? ` · VLAN ${s.switch.enable_vlan ? '开' : '关'}` : '';
  info.textContent = `${ports.length - internal} 个网口`
    + (internal ? ` · ${internal} 个内部通道` : '') + vlanStr;

  for (const p of ports) {
    const d = div('swp ' + (p.link === 'up' ? 'up' : 'down') + (isInternal(p) ? ' internal' : ''));
    const top = div('top');
    top.appendChild(span('led'));
    top.appendChild(span('pn', 'port' + p.n));
    d.appendChild(top);

    const plugs = byPort[p.n] || [];
    const jack = div('jack' + (plugs.length ? ' plugged' : ''));
    if (plugs.length) {
      // 同墙口统一一个主色（去重，避免多条 macvlan 把插孔切花）
      const cols = [...new Set(plugs.map(l => cableMainColor(l.dev)))].slice(0, 3);
      jack.style.background = cols.length === 1 ? cols[0]
        : `linear-gradient(90deg, ${cols.map((c, i) =>
          `${c} ${(i * 100 / cols.length).toFixed(1)}% ${((i + 1) * 100 / cols.length).toFixed(1)}%`).join(', ')})`;
    }
    d.appendChild(jack);

    d.appendChild(div('pl', p.label || '未命名'));
    d.appendChild(div('ps', p.link === 'up' ? (p.speed || '已连接') : '未连接'));
    if (plugs.length) d.appendChild(div('who', plugs.map(l => l.dev).join(' · ')));
    box.appendChild(d);
  }
}

function drawHeader(s) {
  const last = document.getElementById('last');
  if (s.ts) {
    last.textContent = '最后更新于 ' + s.ts.slice(11) + (s.age != null ? `（${s.age} 秒前）` : '');
    last.classList.toggle('stale', !!s.stale);
  } else {
    last.textContent = '最后更新于 --:--:--';
    last.classList.add('stale');
  }

  const banner = document.getElementById('banner');
  const err = (s.poll && s.poll.last_error) || (!s.ok ? s.error : null);
  if (err) {
    banner.textContent = err;
    banner.classList.remove('hidden');
  } else if (s.stale) {
    banner.textContent = '数据已陈旧：超过 90 秒没有成功轮询，监控可能已停摆';
    banner.classList.remove('hidden');
  } else {
    banner.classList.add('hidden');
  }
}

function setDeckBtnState(elBtn, isOn, tone) {
  elBtn.classList.remove('active-ok', 'active-escort', 'active-off', 'is-dim');
  elBtn.setAttribute('aria-pressed', isOn ? 'true' : 'false');
  if (isOn) {
    elBtn.classList.add('active-' + tone);
  } else {
    elBtn.classList.add('is-dim');
  }
}

function showDeckError(msg) {
  const poolSec = document.getElementById('pool');
  if (poolSec && !poolSec.classList.contains('hidden')) {
    showPoolFeedback('bad', msg);
    return;
  }
  const banner = document.getElementById('banner');
  if (banner) {
    banner.textContent = msg;
    banner.classList.remove('hidden');
  }
}

function drawControlDeck(s) {
  const deck = document.getElementById('control-deck');
  const eCard = document.getElementById('escort-card');
  const bCard = document.getElementById('bond-card');
  if (!deck || !eCard || !bCard) return;

  const ec = s.escort_ctrl || {};
  const rEsc = s.escort || ec.router || null;
  const hasEscort = Boolean(rEsc || ec.available === true);
  const hasBond = Boolean(s.bond != null);

  eCard.classList.toggle('hidden', !hasEscort);
  bCard.classList.toggle('hidden', !hasBond);
  deck.classList.toggle('hidden', !hasEscort && !hasBond);

  if (hasEscort) {
    const mode = ec.mode || 'auto';
    const active = Boolean(ec.active || (rEsc && rEsc.active));
    const edev = (rEsc && rEsc.dev) || ec.dev || 'eth1';
    const totalLines = (s.summary && s.summary.total) || 0;
    const otherLines = Math.max(0, totalLines - 1);

    const eSub = document.getElementById('escort-sub');
    const eLed = document.getElementById('escort-led');
    const eMeta = document.getElementById('escort-meta');
    const bAuto = document.getElementById('escort-auto');
    const bOn = document.getElementById('escort-on');
    const bOff = document.getElementById('escort-off');

    if (eSub) eSub.textContent = `${edev} 物理独占 · 15 分钟心跳自愈`;
    eCard.classList.toggle('escort-active', active);
    eCard.classList.toggle('warn-active', Boolean(ec.eth1_warn));
    eLed.className = 'deck-led ' + (ec.eth1_warn ? 'warn' : (active ? 'escort' : (mode === 'force_off' ? 'off' : 'idle')));
    setDeckBtnState(bAuto, mode === 'auto', active ? 'escort' : 'ok');
    setDeckBtnState(bOn, mode === 'force_on', 'escort');
    setDeckBtnState(bOff, mode === 'force_off', 'off');
    bAuto.disabled = deckBusy;
    bOn.disabled = deckBusy;
    bOff.disabled = deckBusy;

    const parts = [];
    if (active) {
      parts.push(`护航激活中（${edev} 物理独占` + (otherLines ? `，其余设备走 ${otherLines} 线` : '') + '）');
      if (ec.detected_game) parts.push('识别游戏：' + ec.detected_game);
      else if (rEsc && rEsc.reason) parts.push('原因：' + rEsc.reason);
      if (ec.cooldown_left > 0) parts.push(`退出冷却 ${ec.cooldown_left}s`);
      if (rEsc && rEsc.ttl_sec != null && rEsc.ttl_sec > 0) parts.push(`心跳租约剩余 ${Math.ceil(rEsc.ttl_sec / 60)} 分`);
    } else if (mode === 'force_off') {
      parts.push('已强制关闭（忽略自动检测，全屋共享 ECMP）');
    } else if (ec.auto_detect_supported === false) {
      parts.push('自动检测仅支持 Windows，当前平台请使用「强制开启 / 强制关闭」');
    } else {
      parts.push('待机自动监听中（Steam 注册表 RunningAppID + 非 Steam 只读快照）');
      if (ec.detected_game) parts.push('检测到 ' + ec.detected_game + '（防抖确认中…）');
    }
    if (ec.eth1_warn) {
      const rxText = `${((ec.eth1_mbps || 0) / 8).toFixed(1)} MB/s`;
      const txText = `${((ec.eth1_tx_mbps || 0) / 8).toFixed(1)} MB/s`;
      if (ec.eth1_warn_dir === 'both') {
        parts.push(`⚠ ${edev} 后台双向偏高（下行 ${rxText} / 上行 ${txText}），请检查下载/同步`);
      } else if (ec.eth1_warn_dir === 'tx') {
        parts.push(`⚠ ${edev} 后台上行偏高 ${txText}，请检查云同步/上传/文件传输`);
      } else {
        parts.push(`⚠ ${edev} 后台下行偏高 ${rxText}，请检查 Steam/网盘/系统更新`);
      }
    }
    if (ec.last_error) parts.push('错误：' + ec.last_error);
    eMeta.textContent = parts.join(' · ');
  }

  if (hasBond) {
    const bond = s.bond || {};
    const bRunning = Boolean(bond.running);
    const bSub = document.getElementById('bond-sub');
    const bLed = document.getElementById('bond-led');
    const bMeta = document.getElementById('bond-meta');
    const btnBOn = document.getElementById('bond-on');
    const btnBOff = document.getElementById('bond-off');
    const bQuota = document.getElementById('bond-quota');
    const bQuotaVal = document.getElementById('bond-quota-val');
    const bQuotaFill = document.getElementById('bond-quota-fill');

    const shapeMbps = Number(bond.shape_mbps) || 85;
    const tunDev = bond.dev || 'gt0';
    if (bSub) bSub.textContent = `Glorytun ${tunDev} · ${shapeMbps}M CAKE 软限 · 每日双水位保护`;

    const dayBytes = Number(bond.day_user_bytes);
    const hasQuota = Number.isFinite(dayBytes) && dayBytes >= 0;
    const warnGb = Number(bond.warn_gb) || 8;
    const critGb = Number(bond.crit_gb) || 12;
    const dayGb = hasQuota ? dayBytes / 1073741824 : 0;
    const rawCloud = bond.day_cloud_bytes != null ? bond.day_cloud_bytes : bond.day_aliyun_bytes;
    const cloudGb = hasQuota ? (Number(rawCloud) || dayBytes * 2.125) / 1073741824 : 0;
    const qLevel = !hasQuota ? 'ok' : (dayGb >= critGb ? 'bad' : (dayGb >= warnGb ? 'warn' : 'ok'));

    bCard.classList.toggle('bond-active', bRunning && qLevel === 'ok');
    bCard.classList.toggle('warn-active', qLevel === 'warn');
    bCard.classList.toggle('bad-active', qLevel === 'bad');
    bLed.className = 'deck-led ' + (qLevel === 'bad' ? 'bad' : (qLevel === 'warn' ? 'warn' : (bRunning ? ((bond.up_ok || 0) >= 4 ? 'ok' : 'warn') : 'off')));
    setDeckBtnState(btnBOn, bRunning, 'ok');
    setDeckBtnState(btnBOff, !bRunning, 'off');
    btnBOn.disabled = deckBusy;
    btnBOff.disabled = deckBusy;

    if (bRunning) {
      bMeta.textContent = `运行中 · 隧道 ${tunDev} · 聚合路径 ${bond.up_ok || 0}/${bond.total || 0} UP OK · 限速 ${shapeMbps}M`;
    } else {
      bMeta.textContent = '已关闭 · 隧道已停用，所有国内流量走本地多线 ECMP';
    }
    if (bQuota && bQuotaVal && bQuotaFill) {
      if (hasQuota) {
        bQuota.classList.remove('hidden', 'q-ok', 'q-warn', 'q-bad');
        bQuota.classList.add('q-' + qLevel);
        const pct = Math.min(100, (dayGb / critGb) * 100);
        const label = dayGb < 0.1
          ? `${(dayBytes / 1048576).toFixed(1)} MB / ${warnGb}.0 GB`
          : `${dayGb.toFixed(2)} / ${warnGb}.0 GB`;
        const tag = qLevel === 'bad' ? ' · ⚠ 触发红警' : (qLevel === 'warn' ? ' · ⚠ 接近上限' : '');
        bQuotaVal.textContent = label + tag;
        bQuotaFill.style.width = pct.toFixed(1) + '%';
        bQuota.title = `${bond.day_date || '今日'} 用户流量 ${dayGb.toFixed(2)} GB · 云端双向估算 ${cloudGb.toFixed(2)} GB (×2.125) · 警戒 ${warnGb} GB / 红线 ${critGb} GB`;
      } else {
        bQuota.classList.add('hidden');
      }
    }
  }
}

async function setEscortModeUI(mode) {
  if (deckBusy) return;
  deckBusy = true;
  if (lastState) drawControlDeck(lastState);
  try {
    const r = await fetch('/api/escort', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ mode }),
    });
    const res = await r.json();
    if (!res.ok) showDeckError(res.message || res.error || '切换游戏护航失败');
  } catch (e) {
    showDeckError('切换游戏护航请求失败：' + e);
  } finally {
    deckBusy = false;
    setTimeout(tick, 350);
  }
}

async function setBondEnabledUI(enabled) {
  if (deckBusy) return;
  deckBusy = true;
  if (lastState) drawControlDeck(lastState);
  try {
    const r = await fetch('/api/bond', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ enabled }),
    });
    const res = await r.json();
    if (!res.ok) showDeckError(res.message || res.error || '切换单流聚合失败');
  } catch (e) {
    showDeckError('切换单流聚合请求失败：' + e);
  } finally {
    deckBusy = false;
    setTimeout(tick, 450);
  }
}

function render(s, h) {
  syncPalette(s);
  drawHeader(s);
  drawReadout(s);
  drawControlDeck(s);
  drawDetail(s);
  drawPool(s);
  const sig = JSON.stringify([s.ts, s.ok, s.summary, s.tree, s.switch, selected,
    (s.lines || []).map(l => [l.dev, l.acct, l.ip, l.display, l.state, l.rate, l.wall.group,
      l.pool_acct ? [l.pool_acct.id, l.pool_acct.others] : null])]);
  if (sig !== lastSig) {
    lastSig = sig;
    drawTree(s);
    drawSwitch(s);
  }
  const tlSig = JSON.stringify(h);
  if (tlSig !== lastTlSig) {
    lastTlSig = tlSig;
    drawTimeline(h, s);
  }
}

async function tick() {
  try {
    const [rs, rh] = await Promise.all([
      fetch('/api/state', { cache: 'no-store' }).then(r => r.json()),
      fetch('/api/history', { cache: 'no-store' }).then(r => r.json()),
    ]);
    lastState = rs;
    lastHist = rh;
    render(rs, rh);
  } catch (e) {
    const b = document.getElementById('banner');
    b.textContent = '本地服务无响应：' + e;
    b.classList.remove('hidden');
  }
}

function toggleLine(dev) {
  selected = (selected === dev) ? null : dev;
  lastSig = null;
  lastDetailSig = null;
  lastPoolSig = null;
  if (lastState) render(lastState, lastHist);
}

document.getElementById('mode-auto').addEventListener('click', () => {
  if (lastState && lastState.pool && lastState.pool.auto_swap) return;
  runPoolAction({ action: 'set-mode', mode: 'auto' }, '正在切换为自动换号模式…');
});

document.getElementById('mode-manual').addEventListener('click', () => {
  if (lastState && lastState.pool && !lastState.pool.auto_swap) return;
  runPoolAction({ action: 'set-mode', mode: 'manual' }, '正在切换为手动换号模式…');
});

document.getElementById('pool-check-all').addEventListener('click', () => {
  runPoolAction({ action: 'check', target: 'all' }, '正在全池只读体检所有账号（约 1 秒/个）…');
});

document.getElementById('pool-add-toggle').addEventListener('click', () => {
  const f = document.getElementById('pool-add-form');
  f.classList.toggle('hidden');
  if (!f.classList.contains('hidden')) document.getElementById('pool-add-user').focus();
});

document.getElementById('pool-add-cancel').addEventListener('click', () => {
  const f = document.getElementById('pool-add-form');
  f.reset();
  f.classList.add('hidden');
});

document.getElementById('pool-add-form').addEventListener('submit', async (e) => {
  e.preventDefault();
  const u = document.getElementById('pool-add-user').value.trim();
  const p = document.getElementById('pool-add-pass').value;
  const n = document.getElementById('pool-add-note').value.trim();
  if (!u || !p) return;
  document.getElementById('pool-add-pass').value = '';
  await runPoolAction({ action: 'add', user: u, password: p, note: n || '面板新增' },
    `正在向账号池添加 ${u}…`);
  document.getElementById('pool-add-form').reset();
  document.getElementById('pool-add-form').classList.add('hidden');
});

document.getElementById('pool-retired-toggle').addEventListener('click', () => {
  retiredOpen = !retiredOpen;
  const w = document.getElementById('pool-retired-wrap');
  w.classList.toggle('hidden', !retiredOpen);
  if (retiredOpen) loadRetired();
});

document.getElementById('pool-retired-refresh').addEventListener('click', () => {
  loadRetired();
});

document.getElementById('pool-feedback-close').addEventListener('click', () => {
  document.getElementById('pool-feedback').classList.add('hidden');
});

document.getElementById('tree').addEventListener('click', (e) => {
  const g = e.target.closest('.node.line');
  if (g) toggleLine(g.getAttribute('data-dev'));
});

document.getElementById('tree').addEventListener('keydown', (e) => {
  if (e.key !== 'Enter' && e.key !== ' ') return;
  const g = e.target.closest('.node.line');
  if (!g) return;
  e.preventDefault();
  toggleLine(g.getAttribute('data-dev'));
});

document.getElementById('escort-auto').addEventListener('click', () => setEscortModeUI('auto'));
document.getElementById('escort-on').addEventListener('click', () => setEscortModeUI('force_on'));
document.getElementById('escort-off').addEventListener('click', () => setEscortModeUI('force_off'));
document.getElementById('bond-on').addEventListener('click', () => setBondEnabledUI(true));
document.getElementById('bond-off').addEventListener('click', () => setBondEnabledUI(false));

document.getElementById('refresh').addEventListener('click', async () => {
  const b = document.getElementById('refresh');
  b.disabled = true;
  try { await fetch('/api/refresh', { method: 'POST' }); } catch (e) { /* 下次轮询会反映 */ }
  setTimeout(() => { b.disabled = false; }, 1500);
  setTimeout(tick, 1200);
});

setInterval(tick, 3000);
tick();
