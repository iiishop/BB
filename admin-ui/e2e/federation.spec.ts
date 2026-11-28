import { spawn, type ChildProcessWithoutNullStreams } from 'node:child_process';
import { mkdirSync } from 'node:fs';
import { resolve } from 'node:path';
import { createInterface } from 'node:readline';
import { expect, test, type Page } from '@playwright/test';
import { pythonInvocation } from '../tests/helpers/python';

interface LiveEndpoints {
  a_admin: string;
  a_business: string;
  b_admin: string;
  b_business: string;
  c_admin: string;
}

const INITIAL_PASSWORD = 'admin';

function attachGuards(page: Page, pageErrors: string[], cspViolations: string[]) {
  page.on('pageerror', (error) => pageErrors.push(error.message));
  page.on('console', (message) => {
    const text = message.text();
    if (/Content Security Policy|Refused to/i.test(text)) cspViolations.push(text);
  });
}

async function loginAndRotatePassword(page: Page, baseUrl: string, newPassword: string) {
  await page.goto(`${baseUrl}/admin/login`);
  await expect(page.getByRole('heading', { name: '管理员登录' })).toBeVisible();
  await page.getByLabel('用户名').fill('admin');
  await page.getByLabel('密码', { exact: true }).fill(INITIAL_PASSWORD);
  await page.getByRole('button', { name: '登录' }).click();

  await expect(page.getByRole('heading', { name: '修改管理员密码' })).toBeVisible();
  await page.getByLabel('当前密码').fill(INITIAL_PASSWORD);
  await page.getByLabel(/^新密码/).fill(newPassword);
  await page.getByLabel('再次输入新密码').fill(newPassword);
  await page.getByRole('button', { name: '修改密码并退出所有会话' }).click();

  await expect(page.getByRole('heading', { name: '管理员登录' })).toBeVisible();
  await page.getByLabel('密码', { exact: true }).fill(newPassword);
  await page.getByRole('button', { name: '登录' }).click();
  await expect(page.getByRole('heading', { name: '欢迎，admin' })).toBeVisible();
}

test('DEA-541/542 admin UI: real A/B/C federation pairing, 4-word SAS, 2B rebind notice & key mismatch', async ({
  browser,
}) => {
  mkdirSync('.evidence/federation', { recursive: true });
  const pageErrors: string[] = [];
  const cspViolations: string[] = [];

  const { command, args, env } = pythonInvocation();
  const script = resolve(process.cwd(), 'tests/contract/federation_live_server.py');
  const child: ChildProcessWithoutNullStreams = spawn(command, [...args, script], {
    cwd: process.cwd(),
    env: {
      ...env,
      BB_ADMIN_UI_DIRECTORY: resolve(process.cwd(), 'dist'),
    },
    stdio: ['pipe', 'pipe', 'pipe'],
  });

  const endpoints = await new Promise<LiveEndpoints>((resolveReady, rejectReady) => {
    let stderr = '';
    const timer = setTimeout(() => {
      rejectReady(new Error(`Timed out starting live federation harness.\n${stderr}`));
    }, 30_000);
    child.stderr.on('data', (chunk: Buffer) => {
      stderr += chunk.toString('utf8');
    });
    child.once('exit', (code) => {
      clearTimeout(timer);
      rejectReady(new Error(`Live harness exited (${code}):\n${stderr}`));
    });
    const lines = createInterface({ input: child.stdout });
    lines.once('line', (line) => {
      clearTimeout(timer);
      lines.close();
      resolveReady(JSON.parse(line) as LiveEndpoints);
    });
  });

  const ctxA = await browser.newContext({ viewport: { width: 1440, height: 900 } });
  const ctxB = await browser.newContext({ viewport: { width: 1440, height: 900 } });
  const ctxC = await browser.newContext({ viewport: { width: 1440, height: 900 } });
  const pageA = await ctxA.newPage();
  const pageB = await ctxB.newPage();
  const pageC = await ctxC.newPage();
  attachGuards(pageA, pageErrors, cspViolations);
  attachGuards(pageB, pageErrors, cspViolations);
  attachGuards(pageC, pageErrors, cspViolations);

  try {
    // 1. Node C without business DB -> 503 instance_unavailable in real browser
    await loginAndRotatePassword(pageC, endpoints.c_admin, 'Synthetic-NodeC-E2E-123!');
    await pageC.getByRole('link', { name: '跨服互联', exact: true }).click();
    await expect(pageC.getByText('业务服务尚未就绪')).toBeVisible();
    await expect(pageC.getByText('503 instance_unavailable')).toBeVisible();
    await pageC.screenshot({ path: '.evidence/federation/01-node-c-unavailable.png', fullPage: true });

    // 2. Node A & Node B login and navigate to 跨服互联 (after Home, 配置)
    await loginAndRotatePassword(pageA, endpoints.a_admin, 'Synthetic-NodeA-E2E-123!');
    await expect(pageA.locator('nav .nav__link')).toHaveCount(3);
    await expect(pageA.locator('nav .nav__link').nth(2)).toHaveText('跨服互联');
    await pageA.getByRole('link', { name: '跨服互联', exact: true }).click();
    await expect(pageA.getByRole('heading', { name: '跨服互联' })).toBeVisible();
    await expect(pageA.getByText('尚未绑定公网域名')).toBeVisible();

    await loginAndRotatePassword(pageB, endpoints.b_admin, 'Synthetic-NodeB-E2E-123!');
    await pageB.getByRole('link', { name: '跨服互联', exact: true }).click();
    await expect(pageB.getByRole('heading', { name: '跨服互联' })).toBeVisible();

    // Read Node B's full instance_id from the live UI via GET /admin/api/federation
    const statusB = await pageB.evaluate(async () => {
      const res = await fetch('/admin/api/federation', { credentials: 'same-origin' });
      return res.json() as Promise<{ identity: { instance_id: string } }>;
    });
    const nodeBId = statusB.identity.instance_id;
    expect(nodeBId).toMatch(/^[0-9a-f]{64}$/);

    // 3. Bind Node A -> alpha.bb.test and Node B -> beta.bb.test, then reload to verify readback
    await pageA.locator('#bind-domain-input').fill('alpha.bb.test');
    await pageA.getByRole('button', { name: '绑定本机域名' }).click();
    await expect(pageA.getByText('绑定版本 v1')).toBeVisible();
    await pageA.reload();
    await expect(pageA.locator('.fed-idrow b')).toHaveText('alpha.bb.test');
    await expect(pageA.getByText('HTTPS 正常')).toBeVisible();
    await pageA.screenshot({ path: '.evidence/federation/02-node-a-bound.png', fullPage: true });

    await pageB.locator('#bind-domain-input').fill('beta.bb.test');
    await pageB.getByRole('button', { name: '绑定本机域名' }).click();
    await expect(pageB.getByText('绑定版本 v1')).toBeVisible();

    // 4. Node A generates invitation for Node B -> capture 4 SAS words & JSON
    await pageA.getByRole('tab', { name: '发起邀请' }).click();
    await pageA.locator('#invite-domain-input').fill('beta.bb.test');
    await pageA.locator('#invite-instance-id-input').fill(nodeBId);
    await pageA.getByRole('button', { name: '生成定向邀请' }).click();
    await expect(pageA.getByText('定向邀请已生成')).toBeVisible();

    const issuerSasWords = await pageA.locator('.fed-invite-out .fed-code span').allTextContents();
    expect(issuerSasWords).toHaveLength(4);
    const invitationJson = await pageA.getByLabel('生成的定向邀请 JSON').inputValue();
    expect(invitationJson).toContain('alpha.bb.test');
    await pageA.screenshot({ path: '.evidence/federation/03-node-a-invite.png', fullPage: true });

    // 5. Node B pastes invitation, opens 核对并接受 modal, checks 4 words match, confirms gate
    await pageB.locator('#accept-json-input').fill(invitationJson);
    await expect(pageB.getByText('待你核对 · 1')).toBeVisible();
    await pageB.getByRole('button', { name: '核对并接受' }).click();

    const acceptDialog = pageB.getByRole('dialog');
    await expect(acceptDialog).toBeVisible();
    const recipientSasWords = await acceptDialog.locator('.fed-code span').allTextContents();
    expect(recipientSasWords).toEqual(issuerSasWords);

    const confirmBtn = acceptDialog.getByRole('button', { name: '接受并互联' });
    await expect(confirmBtn).toBeDisabled();
    await pageB.screenshot({ path: '.evidence/federation/04-node-b-accept-dialog.png', fullPage: true });

    await acceptDialog.locator('.fed-ckrow input[type="checkbox"]').check();
    await expect(confirmBtn).toBeEnabled();
    await confirmBtn.click();

    await expect(acceptDialog.getByText('配对完成')).toBeVisible();
    await pageB.screenshot({ path: '.evidence/federation/05-node-b-accept-done.png', fullPage: true });
    await acceptDialog.getByRole('button', { name: '完成' }).click();

    // Verify readback after reload on both B and A
    await pageB.reload();
    await expect(pageB.getByRole('heading', { name: '已互联 · 1' })).toBeVisible();
    await expect(pageB.locator('.fed-linkrow')).toContainText('alpha.bb.test');
    await pageB.screenshot({ path: '.evidence/federation/06-node-b-linked.png', fullPage: true });

    await pageA.reload();
    await expect(pageA.getByRole('heading', { name: '已互联 · 1' })).toBeVisible();
    await expect(pageA.locator('.fed-linkrow')).toContainText('beta.bb.test');

    // 6. Node A migrates to new-alpha.bb.test -> bb-server delivers 2B rebind notice to B
    await pageA.locator('#bind-domain-input').fill('new-alpha.bb.test');
    await pageA.getByRole('button', { name: '更换 / 重新验证域名' }).click();
    await expect(pageA.getByText('本机域名已迁移')).toBeVisible();
    await expect(pageA.getByText('绑定版本 v2')).toBeVisible();

    // Wait for A's maintenance loop (5s) to push /federation/v1/rebind to B, refreshing B's UI
    await expect(async () => {
      await pageB.getByRole('button', { name: '刷新状态' }).click();
      await expect(pageB.locator('.fed-linkrow')).toContainText('new-alpha.bb.test');
    }).toPass({ timeout: 20_000, intervals: [1500] });

    await expect(pageB.getByText('已自动切换入口（2B 换域通知）')).toBeVisible();
    await pageB.screenshot({ path: '.evidence/federation/07-node-b-2b-rebind-notice.png', fullPage: true });

    await pageB.getByRole('button', { name: '查看记录' }).click();
    const changeDialog = pageB.getByRole('dialog');
    await expect(changeDialog).toContainText('alpha.bb.test → new-alpha.bb.test');
    await pageB.screenshot({ path: '.evidence/federation/08-node-b-2b-rebind-dialog.png', fullPage: true });
    await changeDialog.getByRole('button', { name: '关闭' }).click();

    // 7. Key mismatch (异钥提示): Node B attempts to refresh A at beta.bb.test (answers with B's key)
    await pageB.locator('.fed-linkrow').getByRole('button', { name: '详情' }).click();
    const partnerDialog = pageB.getByRole('dialog');
    await expect(partnerDialog).toBeVisible();
    await partnerDialog.locator('#partner-refresh-domain').fill('beta.bb.test');
    await partnerDialog.getByRole('button', { name: '探测并刷新伙伴入口' }).click();
    await partnerDialog.getByRole('button', { name: '关闭' }).click();

    await expect(pageB.getByText('旧地址或目标入口已由另一实例应答')).toBeVisible();
    await expect(pageB.getByText('异钥 · 已隔离')).toBeVisible();
    await expect(pageB.locator('.fed-linkrow')).toContainText('new-alpha.bb.test');
    await pageB.screenshot({ path: '.evidence/federation/09-node-b-key-mismatch.png', fullPage: true });

    await pageB.getByRole('button', { name: '查看差异' }).click();
    const conflictDialog = pageB.getByRole('dialog');
    await expect(conflictDialog).toContainText('beta.bb.test 应答了不同实例密钥');
    await pageB.screenshot({ path: '.evidence/federation/10-node-b-key-mismatch-dialog.png', fullPage: true });
    await conflictDialog.getByRole('button', { name: '关闭' }).click();

    expect(cspViolations, cspViolations.join('\n')).toEqual([]);
    expect(pageErrors, pageErrors.join('\n')).toEqual([]);
  } finally {
    await ctxA.close();
    await ctxB.close();
    await ctxC.close();
    await new Promise<void>((done) => {
      const timer = setTimeout(() => {
        child.kill('SIGKILL');
        done();
      }, 10_000);
      child.once('exit', () => {
        clearTimeout(timer);
        done();
      });
      child.stdin.end();
    });
  }
});
