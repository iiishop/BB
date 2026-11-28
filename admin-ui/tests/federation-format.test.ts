import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';
import {
  computeSasWords,
  formatExpiryRemaining,
  formatFingerprint,
  isValidBareDomain,
  isValidHex32,
  parseSignedInvitation,
  shortFingerprint,
} from '../src/lib/federation-format';
import { makeSignedInvitation } from './helpers/fake-api';

describe('federation formatting and verification helpers', () => {
  it('formats 64-char fingerprints and truncates to 4 groups', () => {
    const hex = '4f2a91c7d0b85e33a1e76b2d8c0471f9'.repeat(2);
    expect(formatFingerprint(hex)).toBe(
      '4F2A 91C7 D0B8 5E33 A1E7 6B2D 8C04 71F9 4F2A 91C7 D0B8 5E33 A1E7 6B2D 8C04 71F9',
    );
    expect(shortFingerprint(hex)).toBe('4F2A 91C7 D0B8 5E33…');
  });

  it('validates bare ASCII domains and 64-hex instance IDs', () => {
    expect(isValidBareDomain('alpha.bb.test')).toBe(true);
    expect(isValidBareDomain('new-alpha.bb.test')).toBe(true);
    expect(isValidBareDomain('https://alpha.bb.test')).toBe(false);
    expect(isValidBareDomain('alpha.bb.test:443')).toBe(false);
    expect(isValidBareDomain('localhost')).toBe(false);

    expect(isValidHex32('a'.repeat(64))).toBe(true);
    expect(isValidHex32('A'.repeat(64))).toBe(true);
    expect(isValidHex32('a'.repeat(63))).toBe(false);
    expect(isValidHex32('g'.repeat(64))).toBe(false);
  });

  it('computes identical deterministic 4-word SAS codes across issuer and recipient', () => {
    const a = computeSasWords('1'.repeat(64), '4'.repeat(64), 'alpha.bb.test');
    const b = computeSasWords('1'.repeat(64), '4'.repeat(64), 'ALPHA.BB.TEST ');
    const c = computeSasWords('1'.repeat(64), '4'.repeat(64), 'new-alpha.bb.test');

    expect(a).toHaveLength(4);
    expect(new Set(a).size).toBe(4);
    expect(a).toEqual(b);
    expect(a).not.toEqual(c);
  });

  it('matches official bb-zh-cn-64-v1 vectors from server/contract/federation-pairing-words-v1.json', () => {
    const raw = readFileSync(
      resolve(process.cwd(), '../server/contract/federation-pairing-words-v1.json'),
      'utf8',
    );
    const spec = JSON.parse(raw) as {
      word_list_version: string;
      words: string[];
      vectors: Array<{
        name: string;
        issuer_id: string;
        recipient_id: string;
        issuer_domain: string;
        words: string[];
      }>;
    };
    expect(spec.word_list_version).toBe('bb-zh-cn-64-v1');
    expect(spec.words).toHaveLength(64);
    for (const vec of spec.vectors) {
      expect(
        computeSasWords(vec.issuer_id, vec.recipient_id, vec.issuer_domain),
        vec.name,
      ).toEqual(vec.words);
    }
  });

  it('parses valid SignedInvitation JSON and rejects malformed or mismatched recipients', () => {
    const invite = makeSignedInvitation();
    const valid = parseSignedInvitation(JSON.stringify(invite), '4'.repeat(64));
    expect(valid.ok).toBe(true);

    const wrongTarget = parseSignedInvitation(JSON.stringify(invite), '9'.repeat(64));
    expect(wrongTarget.ok).toBe(false);
    if (!wrongTarget.ok) {
      expect(wrongTarget.error).toContain('接收方实例 ID 与本机不匹配');
    }

    const badJson = parseSignedInvitation('{not json', '4'.repeat(64));
    expect(badJson.ok).toBe(false);

    const badSig = parseSignedInvitation(
      JSON.stringify({ ...invite, signature: 'xyz' }),
      '4'.repeat(64),
    );
    expect(badSig.ok).toBe(false);
  });

  it('formats remaining expiry cleanly', () => {
    expect(formatExpiryRemaining(1000, 1000)).toBe('已过期');
    expect(formatExpiryRemaining(1045, 1000)).toBe('45 秒后失效');
    expect(formatExpiryRemaining(1900, 1000)).toBe('15 分钟后失效');
    expect(formatExpiryRemaining(4900, 1000)).toBe('1 小时 5 分钟后失效');
  });
});
