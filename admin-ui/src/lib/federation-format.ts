import type { SignedInvitation } from '../api/types';

const LABEL_PATTERN = '[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?';
const DOMAIN_RE = new RegExp(
  `^(?:${LABEL_PATTERN}\\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$`,
);
const HEX32_RE = /^[0-9a-f]{64}$/;
const SIG_RE = /^[0-9a-f]{128}$/;

const AVATAR_PALETTE = [
  '#0e6f68',
  '#4a7fb5',
  '#7a8f4a',
  '#c07a3a',
  '#8a5fb0',
  '#cf5038',
];

// 64 unambiguous two-character Chinese words for out-of-band SAS read-back.
const SAS_WORDS = [
  '雾灯', '铜线', '松果', '白鹭', '潮汐', '港口', '青苔', '云杉',
  '风铃', '茶盏', '砂砾', '星轨', '竹笛', '晚钟', '溪石', '渡船',
  '琥珀', '纸鸢', '珊瑚', '霜叶', '陶罐', '灯塔', '苔藓', '晨露',
  '苇草', '松针', '渔火', '石桥', '麦浪', '雪松', '墨砚', '蒲扇',
  '海盐', '贝壳', '山岚', '木樨', '银杏', '柳絮', '画舫', '归雁',
  '青瓷', '朱砂', '琉璃', '翠微', '锦鲤', '苍梧', '南风', '北辰',
  '东篱', '西窗', '春水', '秋毫', '夏蝉', '冬梅', '月魄', '日影',
  '雷鸣', '雨燕', '露珠', '虹桥', '泉眼', '林梢', '岸芷', '汀兰',
] as const;

const SHA256_K = new Uint32Array([
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
]);

function rotr(value: number, shift: number): number {
  return (value >>> shift) | (value << (32 - shift));
}

function sha256Bytes(input: Uint8Array): Uint8Array {
  const bitLen = input.length * 8;
  const paddedLen = Math.ceil((input.length + 9) / 64) * 64;
  const buf = new Uint8Array(paddedLen);
  buf.set(input);
  buf[input.length] = 0x80;
  const view = new DataView(buf.buffer);
  view.setUint32(paddedLen - 8, Math.floor(bitLen / 0x100000000), false);
  view.setUint32(paddedLen - 4, bitLen >>> 0, false);

  const h = new Uint32Array([
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
  ]);
  const w = new Uint32Array(64);

  for (let offset = 0; offset < paddedLen; offset += 64) {
    for (let i = 0; i < 16; i += 1) {
      w[i] = view.getUint32(offset + i * 4, false);
    }
    for (let i = 16; i < 64; i += 1) {
      const s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
      const s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) >>> 0;
    }

    let [a, b, c, d, e, f, g, hh] = h;
    for (let i = 0; i < 64; i += 1) {
      const S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      const ch = (e & f) ^ (~e & g);
      const temp1 = (hh + S1 + ch + SHA256_K[i] + w[i]) >>> 0;
      const S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      const maj = (a & b) ^ (a & c) ^ (b & c);
      const temp2 = (S0 + maj) >>> 0;

      hh = g;
      g = f;
      f = e;
      e = (d + temp1) >>> 0;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) >>> 0;
    }

    h[0] = (h[0] + a) >>> 0;
    h[1] = (h[1] + b) >>> 0;
    h[2] = (h[2] + c) >>> 0;
    h[3] = (h[3] + d) >>> 0;
    h[4] = (h[4] + e) >>> 0;
    h[5] = (h[5] + f) >>> 0;
    h[6] = (h[6] + g) >>> 0;
    h[7] = (h[7] + hh) >>> 0;
  }

  const out = new Uint8Array(32);
  const outView = new DataView(out.buffer);
  for (let i = 0; i < 8; i += 1) {
    outView.setUint32(i * 4, h[i], false);
  }
  return out;
}

export function formatFingerprint(hex: string): string {
  const clean = hex.trim().toUpperCase();
  if (!clean) return '—';
  return clean.match(/.{1,4}/g)?.join(' ') ?? clean;
}

export function shortFingerprint(hex: string, groups = 4): string {
  const clean = hex.trim().toUpperCase();
  if (!clean) return '—';
  const parts = clean.match(/.{1,4}/g) ?? [clean];
  if (parts.length <= groups) return parts.join(' ');
  return `${parts.slice(0, groups).join(' ')}…`;
}

export function normalizeDomain(raw: string): string {
  return raw.trim().toLowerCase();
}

export function isValidBareDomain(raw: string): boolean {
  const domain = normalizeDomain(raw);
  return domain.length > 0 && domain.length <= 253 && DOMAIN_RE.test(domain);
}

export function normalizeHex32(raw: string): string {
  return raw.trim().toLowerCase();
}

export function isValidHex32(raw: string): boolean {
  return HEX32_RE.test(normalizeHex32(raw));
}

export function instanceDisplayName(domain: string | null | undefined, instanceId: string): string {
  const clean = domain?.trim();
  if (clean) return clean;
  return `实例 ${instanceId.slice(0, 8).toUpperCase()}`;
}

export function instanceInitial(domain: string | null | undefined, instanceId: string): string {
  const source = (domain?.trim() || instanceId.trim()).replace(/^[^a-zA-Z0-9\u4e00-\u9fff]+/, '');
  return (source.slice(0, 1) || 'B').toUpperCase();
}

export function instanceToneClass(seed: string): string {
  let hash = 0;
  for (let i = 0; i < seed.length; i += 1) {
    hash = (hash * 31 + seed.charCodeAt(i)) >>> 0;
  }
  return `fed-av--tone-${hash % AVATAR_PALETTE.length}`;
}

/**
 * Deterministic 4-word verification code computed locally from shared pairing
 * fields so issuer and recipient admins can compare voices out-of-band before
 * confirming an invitation. (Client-side SAS; server contract does not yet emit
 * a canonical word list.)
 */
export function computeSasWords(
  issuerId: string,
  recipientId: string,
  issuerDomain: string,
): [string, string, string, string] {
  const material = `BB-federation-sas-v1\n${normalizeHex32(issuerId)}\n${normalizeHex32(recipientId)}\n${normalizeDomain(issuerDomain)}`;
  const digest = sha256Bytes(new TextEncoder().encode(material));
  const pool = [...SAS_WORDS];
  const chosen: string[] = [];
  for (let i = 0; i < 4; i += 1) {
    const idx = digest[i] % pool.length;
    chosen.push(pool[idx]);
    pool.splice(idx, 1);
  }
  return [chosen[0], chosen[1], chosen[2], chosen[3]];
}

export function formatTimestamp(seconds: number): string {
  if (!Number.isFinite(seconds) || seconds <= 0) return '—';
  return new Date(seconds * 1000).toLocaleString('zh-CN', { hour12: false });
}

export function formatExpiryRemaining(expiresAt: number, nowSeconds = Math.floor(Date.now() / 1000)): string {
  const delta = Math.floor(expiresAt - nowSeconds);
  if (delta <= 0) return '已过期';
  if (delta < 60) return `${delta} 秒后失效`;
  const minutes = Math.floor(delta / 60);
  if (minutes < 60) return `${minutes} 分钟后失效`;
  const hours = Math.floor(minutes / 60);
  const remMinutes = minutes % 60;
  return remMinutes > 0 ? `${hours} 小时 ${remMinutes} 分钟后失效` : `${hours} 小时后失效`;
}

export type ParsedInvitationResult =
  | { ok: true; invitation: SignedInvitation }
  | { ok: false; error: string };

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

export function parseSignedInvitation(
  raw: string,
  localInstanceId?: string | null,
): ParsedInvitationResult {
  const trimmed = raw.trim();
  if (!trimmed) {
    return { ok: false, error: '请先粘贴对方发来的定向邀请 JSON。' };
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(trimmed);
  } catch {
    return { ok: false, error: '邀请内容不是有效的 JSON，请完整复制对方生成的邀请。' };
  }
  if (!isRecord(parsed) || !isRecord(parsed.payload) || typeof parsed.signature !== 'string') {
    return { ok: false, error: '邀请格式缺少 payload 或 signature 字段。' };
  }
  if (!SIG_RE.test(parsed.signature)) {
    return { ok: false, error: '邀请签名格式无效（应为 128 位小写十六进制）。' };
  }
  const payload = parsed.payload;
  if (
    typeof payload.invite_id !== 'string' ||
    !HEX32_RE.test(payload.invite_id) ||
    typeof payload.recipient_id !== 'string' ||
    !HEX32_RE.test(payload.recipient_id) ||
    typeof payload.expires_at !== 'number' ||
    !Number.isInteger(payload.expires_at) ||
    payload.expires_at < 0
  ) {
    return { ok: false, error: '邀请载荷缺少有效 invite_id、recipient_id 或 expires_at。' };
  }
  if (!isRecord(payload.issuer) || !isRecord(payload.issuer.identity)) {
    return { ok: false, error: '邀请载荷缺少发起方身份绑定信息。' };
  }
  const issuer = payload.issuer;
  const identity = issuer.identity as Record<string, unknown>;
  if (
    typeof identity.instance_id !== 'string' ||
    !HEX32_RE.test(identity.instance_id) ||
    typeof identity.public_key !== 'string' ||
    !HEX32_RE.test(identity.public_key) ||
    typeof issuer.domain !== 'string' ||
    !isValidBareDomain(issuer.domain) ||
    typeof issuer.revision !== 'number' ||
    !Number.isInteger(issuer.revision) ||
    issuer.revision < 1
  ) {
    return { ok: false, error: '邀请中的发起方域名、版本号或公钥指纹格式无效。' };
  }
  if (localInstanceId && payload.recipient_id !== localInstanceId) {
    return { ok: false, error: '这份邀请的接收方实例 ID 与本机不匹配，无法在本机确认。' };
  }
  if (localInstanceId && identity.instance_id === localInstanceId) {
    return { ok: false, error: '不能在本机确认由本机签发的邀请。' };
  }
  return {
    ok: true,
    invitation: parsed as unknown as SignedInvitation,
  };
}
