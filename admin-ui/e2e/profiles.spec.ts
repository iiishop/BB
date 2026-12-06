import { expect, test, type APIRequestContext, type Page } from '@playwright/test';
import { execFileSync } from 'node:child_process';

const admin = 'http://127.0.0.1:9478';
const business = 'http://127.0.0.1:9479';
const password = 'Synthetic-Profiles-2026!';
const userPassword = 'Abc123';
const png = Buffer.from(
  'iVBORw0KGgoAAAANSUhEUgAAAAgAAAAICAIAAABLbSncAAAAFElEQVR4nGN8VKjHgA0wYRUdtBIAMZEBkU/tAOcAAAAASUVORK5CYII=',
  'base64',
);

type User = { account: string; token: string };
type Group = { group_number: string; conversation: { id: string; type: string } };

async function register(request: APIRequestContext, username: string): Promise<User> {
  const response = await request.post(business + '/auth/register', { data: { username, password: userPassword } });
  expect(response.status()).toBe(201);
  const { account } = await response.json();
  const login = await request.post(business + '/auth/login', { data: { account, password: userPassword } });
  expect(login.ok()).toBeTruthy();
  return { account, token: (await login.json()).token };
}

async function groupCall<T>(
  request: APIRequestContext, user: User, route: string, data: Record<string, unknown> = {},
): Promise<T> {
  const response = await request.post(business + '/chat/' + route, {
    headers: { Authorization: `Bearer ${user.token}` },
    data,
  });
  expect(response.ok(), await response.text()).toBeTruthy();
  return response.json();
}

async function join(request: APIRequestContext, peer: User, owner: User, group: Group) {
  await groupCall(request, peer, 'groups/apply', { conversation: group.conversation });
  const { items } = await groupCall<{
    items: { id: string; type: string; actions: { id: string }[] }[];
  }>(request, owner, 'notices/list');
  const application = items.find((item) => item.type === 'group_application' &&
    item.actions.some((action) => action.id === 'approve'));
  expect(application).toBeDefined();
  await groupCall(request, owner, 'notices/execute_action', {
    notification_id: application?.id,
    action_id: 'approve',
  });
}

async function openProfiles(page: Page) {
  await page.goto('/admin/profiles');
  await expect(page.getByRole('heading', { name: '管理员登录' })).toBeVisible();
  await page.getByLabel('用户名').fill('admin');
  await page.getByLabel('密码', { exact: true }).fill(password);
  await page.getByRole('button', { name: '登录' }).click();
  await page.getByRole('link', { name: '用户与群组' }).click();
  await expect(page.getByRole('heading', { name: '本站用户与群组' })).toBeVisible();
}

test.beforeAll(async ({ playwright }) => {
  const context = await playwright.request.newContext({ baseURL: admin });
  try {
    const headers = { Origin: admin, 'X-BB-Admin': '1' };
    const login = await context.post('/admin/api/login', { headers, data: { username: 'admin', password: 'admin' } });
    if (login.status() === 401) {
      const current = await context.post('/admin/api/login', { headers, data: { username: 'admin', password } });
      expect(current.status()).toBe(200);
      return;
    }
    expect(login.status()).toBe(200);
    const { csrf_token } = await login.json();
    const change = await context.post('/admin/api/password', {
      headers: { ...headers, 'X-CSRF-Token': csrf_token },
      data: { old_password: 'admin', new_password: password },
    });
    expect(change.status()).toBe(204);
  } finally {
    await context.dispose();
  }
});

test('chat audit displays a retained original and a receiver tombstone @chat-audit', async ({ page, request }) => {
  const source = await register(request, '审计样例发送人');
  const viewer = await register(request, '审计样例接收人');
  const conversation = {
    type: 'direct', id: 'dm:' + [source.account, viewer.account].sort().join(':'),
  };
  const sendAndRecall = async (nonce: string, text: string) => {
    const headers = { Authorization: `Bearer ${source.token}` };
    const sent = await request.post(business + '/chat/app/messages', {
      headers, data: { conversation, client_nonce: nonce, content: [{ type: 'text', text }] },
    });
    expect(sent.ok(), await sent.text()).toBe(true);
    const { id } = await sent.json();
    const receipt = await request.post(business + `/chat/app/messages/${id}/recall`, {
      headers, data: { conversation },
    });
    expect(receipt.ok(), await receipt.text()).toBe(true);
    return id as string;
  };
  const original = '本机保留的审计样例正文';
  const erased = '接收服已抹除的样例正文';
  const retainedId = await sendAndRecall('audit-retained', original);
  const redactedId = await sendAndRecall('audit-receiver', erased);
  // Seed the receiver storage shape in the isolated fixture. Both management
  // endpoints below still read the real database through the authenticated app.
  execFileSync('uv', ['run', '--project', '../server', '--locked', 'python', '-c', [
    'import sqlite3, sys',
    'with sqlite3.connect(".evidence/profiles/business.db") as db:',
    '    cursor = db.execute("UPDATE chat_recall_audit SET original_payload = NULL WHERE conversation_id = ? AND message_id = ?", sys.argv[1:])',
    '    assert cursor.rowcount == 1',
  ].join('\n'), conversation.id, redactedId]);

  await page.goto('/admin/chat-audit');
  await expect(page.getByRole('heading', { name: '管理员登录' })).toBeVisible();
  await page.getByLabel('用户名').fill('admin');
  await page.getByLabel('密码', { exact: true }).fill(password);
  await page.getByRole('button', { name: '登录' }).click();
  await page.getByRole('link', { name: '聊天审计' }).click();
  await page.getByLabel('会话 ID').fill(conversation.id);
  await page.getByRole('button', { name: '查询' }).click();
  await expect(page.getByRole('row', { name: new RegExp(retainedId) })).toContainText('已撤回');
  await page.getByRole('button', { name: retainedId }).click();
  const detail = page.getByRole('region', { name: '撤回详情' });
  await expect(detail).toContainText(original);
  await expect(detail).toContainText('审计样例发送人');
  await expect(detail.locator('time')).toHaveAttribute('datetime', /T/);
  await page.screenshot({ path: '.evidence/profiles/screens/chat-audit-retained.png' });
  await page.getByRole('button', { name: redactedId }).click();
  await expect(detail).toContainText('此服务器仅保留撤回记录，原文已抹除。');
  await expect(detail).not.toContainText(original);
  await expect(detail).not.toContainText(erased);
  await page.screenshot({ path: '.evidence/profiles/screens/chat-audit-redacted.png' });
  await detail.getByRole('button', { name: '关闭详情' }).click();
  await expect(page.getByRole('button', { name: redactedId })).toBeFocused();
});

test('DEA-538 profile drawer, real avatars and independent readback @profile-edit', async ({ page, request }) => {
  const users: User[] = [];
  for (let i = 0; i < 10; i += 1) users.push(await register(request, '林小满'));
  users.sort((a, b) => a.account.localeCompare(b.account));
  const target = users[8]!;
  const peer = users[0]!;
  const groups: Group[] = [];
  for (let i = 0; i < 7; i += 1) {
    groups.push(await groupCall(request, target, 'groups/create', {
      name: '凌晨三点的便利店', operation_id: 'group-' + i,
    }));
  }
  groups.sort((a, b) => a.group_number.localeCompare(b.group_number));
  const group = groups[6]!;
  await join(request, peer, target, group);
  await join(request, users[9]!, target, group);

  const errors: string[] = [];
  page.on('pageerror', (error) => errors.push(error.message));
  page.on('console', (message) => {
    if (/Content Security Policy|Refused to/i.test(message.text())) errors.push(message.text());
  });

  await openProfiles(page);
  const scope = page.getByRole('navigation', { name: '列表分页' });
  const record = page.getByRole('button', { name: new RegExp(target.account) });
  await expect(page.getByText('从未发言').first()).toBeVisible();
  await page.screenshot({ path: '.evidence/profiles/screens/01-list.png' });
  await scope.getByRole('button', { name: '下一页' }).click();
  await expect(scope.getByText('第 2 页')).toBeVisible();
  await record.click();

  const drawer = page.getByRole('dialog', { name: /林小满/ });
  await expect(drawer.getByText(`BB 号 ${target.account}`, { exact: false })).toBeVisible();
  await expect(drawer.getByRole('button', { name: '关闭' })).toBeFocused();
  for (const key of ['Tab', 'Shift+Tab']) {
    for (let i = 0; i < 12; i += 1) {
      await page.keyboard.press(key);
      expect(await drawer.evaluate((node) => node.contains(document.activeElement))).toBe(true);
    }
  }
  const nickname = drawer.getByRole('textbox', { name: '昵称' });
  await nickname.fill('未保存的昵称');
  await drawer.getByRole('button', { name: '下一个' }).click();
  const discard = page.getByRole('dialog', { name: '放弃未保存的修改？' });
  await expect(discard.getByRole('button', { name: '继续编辑' })).toBeFocused();
  await discard.getByRole('button', { name: '继续编辑' }).click();
  await expect(nickname).toHaveValue('未保存的昵称');
  await drawer.getByRole('button', { name: '下一个' }).click();
  await discard.getByRole('button', { name: '放弃修改' }).click();
  await expect(drawer.getByText(`BB 号 ${users[9]!.account}`, { exact: false })).toBeVisible();
  await drawer.getByRole('button', { name: '上一个' }).click();
  await expect(nickname).toHaveValue('林小满');
  await page.keyboard.press('Escape');
  await expect(drawer).toHaveCount(0);
  await expect(record).toBeFocused();
  await expect(scope.getByText('第 2 页')).toBeVisible();

  const search = page.getByRole('searchbox');
  await search.fill('无匹配');
  await expect(page.getByText('没有找到匹配的资料')).toBeVisible();
  await search.fill(target.account);
  await expect(page.getByText('1 条', { exact: true })).toBeVisible();
  await record.click();
  await nickname.fill('林小满新昵称');
  await drawer.locator('input[type=file]').setInputFiles({ name: 'avatar.png', mimeType: 'image/png', buffer: png });
  await expect(drawer.getByRole('img', { name: '新头像预览' })).toBeVisible();

  const readbackUrl = new RegExp(`/admin/api/users\\?limit=1&after=${Number(target.account) - 1}$`);
  await page.route(readbackUrl, (route) => route.abort(), { times: 1 });
  let patches = 0;
  page.on('request', (incoming) => {
    if (incoming.method() === 'PATCH' && incoming.url().endsWith(`/users/${target.account}`)) patches += 1;
  });
  await drawer.getByRole('button', { name: '保存资料' }).click();
  await expect(drawer.getByRole('alert')).toContainText('资料已写入，读回失败');
  await expect(drawer.getByText('已保存 · 从客户端读回')).toHaveCount(0);
  await drawer.getByRole('button', { name: '重试读回' }).click();
  const updatedDrawer = page.getByRole('dialog', { name: /林小满新昵称/ });
  await expect(updatedDrawer.getByText('已保存 · 从客户端读回')).toBeVisible();
  expect(patches).toBe(1);
  await page.screenshot({ path: '.evidence/profiles/screens/02-user-readback.png' });

  const businessUser = await request.get(business + `/users/${target.account}/profile`, {
    headers: { Authorization: `Bearer ${peer.token}` },
  });
  expect(businessUser.ok()).toBeTruthy();
  const user = await businessUser.json();
  expect(user.username).toBe('林小满新昵称');
  await expect(updatedDrawer.locator('header img')).toHaveAttribute('src', new RegExp(encodeURIComponent(user.avatar_version) + '$'));
  await updatedDrawer.getByRole('button', { name: '关闭' }).click();
  await expect(search).toHaveValue(target.account);
  await expect(record).toBeFocused();

  await page.getByRole('button', { name: '群组', exact: true }).click();
  await scope.getByRole('button', { name: '下一页' }).click();
  const groupRow = page.getByRole('button', { name: new RegExp(group.group_number) });
  await expect(groupRow).toBeVisible();
  await expect(scope.getByText('第 2 页')).toBeVisible();
  await groupRow.click();
  const groupDrawer = page.getByRole('dialog', { name: /凌晨三点的便利店/ });
  await expect(groupDrawer.getByText(new RegExp(`创建者 林小满新昵称 · BB 号 ${target.account}`))).toBeVisible();
  await groupDrawer.getByRole('button', { name: '群成员' }).click();
  await expect(groupDrawer.getByRole('listitem').filter({ hasText: target.account })).toContainText('群主');
  await expect(groupDrawer.getByRole('listitem').filter({ hasText: peer.account })).toContainText('林小满');
  await expect(groupDrawer.getByRole('listitem').filter({ hasText: users[9]!.account })).toContainText('林小满同名');
  await page.screenshot({ path: '.evidence/profiles/screens/03-group-members.png' });

  await groupDrawer.getByRole('button', { name: '群资料', exact: true }).click();
  await groupDrawer.getByRole('textbox', { name: '群名' }).fill('便利店编辑读回');
  await groupDrawer.locator('input[type=file]').setInputFiles({ name: 'avatar.png', mimeType: 'image/png', buffer: png });
  await expect(groupDrawer.getByRole('img', { name: '新头像预览' })).toBeVisible();
  await groupDrawer.getByRole('button', { name: '保存资料' }).click();
  const editedGroup = page.getByRole('dialog', { name: /便利店编辑读回/ });
  await expect(editedGroup.getByText('已保存 · 从客户端读回')).toBeVisible();
  const businessGroup = await groupCall<{ name: string; avatar_version: string }>(
    request, peer, 'groups/find', { group_number: group.group_number },
  );
  expect(businessGroup.name).toBe('便利店编辑读回');
  await expect(editedGroup.locator('header img')).toHaveAttribute('src', new RegExp(encodeURIComponent(businessGroup.avatar_version) + '$'));
  await page.keyboard.press('Escape');
  await expect(groupRow).toBeFocused();
  await expect(scope.getByText('第 2 页')).toBeVisible();
  await groupRow.click();
  for (const [width, height] of [[1920, 1080], [1280, 800], [1024, 768]]) {
    await page.setViewportSize({ width, height });
    await expect(editedGroup).toHaveCSS('width', '486px');
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(width);
  }
  await page.screenshot({ path: '.evidence/profiles/screens/04-desktop-1024.png' });
  expect(errors).toEqual([]);
});

test('DEA-538 confirms exact user and group targets on the live management origin @profile-danger', async ({ page, request }) => {
  const target = await register(request, '删除目标同名');
  const peer = await register(request, '删除目标同名');
  const group = await groupCall<Group>(request, target, 'groups/create', {
    name: '解散目标同名', operation_id: 'danger-one',
  });
  const twinGroup = await groupCall<Group>(request, target, 'groups/create', {
    name: '解散目标同名', operation_id: 'danger-two',
  });
  await openProfiles(page);
  const writes: string[] = [];
  page.on('request', (incoming) => {
    if (incoming.method() === 'POST' && /\/(delete|dissolve)$/.test(incoming.url())) writes.push(incoming.url());
  });

  const query = page.getByRole('searchbox');
  await query.fill(target.account);
  await page.getByRole('button', { name: new RegExp(target.account) }).click();
  const drawer = page.getByRole('dialog', { name: /删除目标同名/ });
  await drawer.getByRole('button', { name: '查看影响并确认' }).click();
  const confirm = page.getByRole('dialog', { name: /删除用户/ });
  await expect(confirm.getByText(`BB 号 ${target.account}`, { exact: true })).toBeVisible();
  await expect(confirm.getByText(/仍存在的群保留该账号的历史发言/)).toBeVisible();
  await expect(confirm.getByText(/唯一剩余成员.*不发送转让通知/)).toBeVisible();
  await expect(confirm.getByRole('button', { name: '取消' })).toBeFocused();
  await page.screenshot({ path: '.evidence/profiles/screens/05-confirm-user.png' });
  await page.keyboard.press('Escape');
  await expect(confirm).toBeHidden();
  await expect(drawer.getByRole('button', { name: '查看影响并确认' })).toBeFocused();
  expect(writes).toEqual([]);
  await drawer.getByRole('button', { name: '关闭' }).click();

  await page.getByRole('button', { name: '群组', exact: true }).click();
  await query.fill(group.group_number);
  await page.getByRole('button', { name: new RegExp(group.group_number) }).click();
  await page.getByRole('button', { name: '查看影响并确认' }).click();
  const groupConfirm = page.getByRole('dialog', { name: /移除群/ });
  await expect(groupConfirm.getByText(`群号 ${group.group_number}`, { exact: true })).toBeVisible();
  await expect(groupConfirm.getByText(/群消息永久清除/)).toBeVisible();
  await page.screenshot({ path: '.evidence/profiles/screens/06-confirm-group.png' });
  const dissolved = page.waitForResponse((response) => response.url().endsWith(`/groups/${group.group_number}/dissolve`));
  await groupConfirm.getByRole('button', { name: '确认移除' }).click();
  const dissolvedResponse = await dissolved;
  expect(dissolvedResponse.status()).toBe(204);
  expect(dissolvedResponse.request().postDataJSON()).toEqual({ confirm_group_number: group.group_number });
  await expect(page.getByText('群已解散。', { exact: true })).toBeVisible();
  await expect(page.getByRole('button', { name: new RegExp(`已解散.*${group.group_number}`) })).toBeVisible();
  await query.fill(twinGroup.group_number);
  await expect(page.getByRole('button', { name: new RegExp(twinGroup.group_number) })).not.toContainText('已解散');

  await page.getByRole('button', { name: '用户', exact: true }).click();
  await query.fill(target.account);
  await page.getByRole('button', { name: new RegExp(target.account) }).click();
  await page.getByRole('button', { name: '查看影响并确认' }).click();
  const deleted = page.waitForResponse((response) => response.url().endsWith(`/users/${target.account}/delete`));
  await confirm.getByRole('button', { name: '确认删除' }).click();
  const deletedResponse = await deleted;
  expect(deletedResponse.status()).toBe(204);
  expect(deletedResponse.request().postDataJSON()).toEqual({ confirm_account: target.account });
  await expect(page.getByText('用户已删除。', { exact: true })).toBeVisible();
  await expect(page.getByText('没有找到匹配的资料')).toBeVisible();
  await query.fill(peer.account);
  await expect(page.getByRole('button', { name: new RegExp(peer.account) })).toBeVisible();
  await page.getByRole('button', { name: '群组', exact: true }).click();
  await query.fill(twinGroup.group_number);
  await expect(page.getByRole('button', { name: new RegExp(`已解散.*${twinGroup.group_number}`) })).toBeVisible();
  expect(writes).toEqual([
    `${admin}/admin/api/groups/${group.group_number}/dissolve`,
    `${admin}/admin/api/users/${target.account}/delete`,
  ]);
});
