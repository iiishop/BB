import { flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { AdminChatRecall, AdminChatRecallSummary } from '../src/api/types';
import { ADMIN_STATE } from '../src/stores/context';
import ChatAuditView from '../src/views/ChatAuditView.vue';
import { deferred, setup } from './helpers/state';

const conversation = 'dm:' + 'a'.repeat(64);
const recorded: AdminChatRecallSummary = {
  conversation_id: conversation, message_id: 'kept', position: 3, status: 'recalled',
  recall: { recalled_at: '2026-01-01T12:34:00Z', recalled_by: 'actor', recalled_by_name: '回收者' },
  has_original: true,
};
const remote = { ...recorded, message_id: 'redacted', position: 4, has_original: false };
const original = '保留正文 <img src=x>';
const json = (value: unknown) => new Response(JSON.stringify(value));

async function open() {
  const { state } = setup();
  await state.restoreSession();
  const wrapper = mount(ChatAuditView, { global: { provide: { [ADMIN_STATE]: state } } });
  await wrapper.get('input').setValue(conversation);
  await wrapper.get('form').trigger('submit');
  await flushPromises();
  return wrapper;
}

afterEach(() => vi.unstubAllGlobals());

describe('ChatAuditView', () => {
  it('loads the scoped list and cursor, and renders a retained record as text', async () => {
    const fetch = vi.fn(async (url: string, init: RequestInit) => {
      expect(init).toMatchObject({ method: 'GET', credentials: 'same-origin', cache: 'no-store' });
      if (url.endsWith('/kept')) return json({ ...recorded, original: { content: original } });
      const query = new URL(url, 'http://localhost').searchParams;
      expect(query.get('conversation_id')).toBe(conversation);
      return query.has('before')
        ? json({ items: [remote], next_before: null })
        : json({ items: [recorded], next_before: 9 });
    });
    vi.stubGlobal('fetch', fetch);
    const wrapper = await open();
    await wrapper.get('.recall-record').trigger('click');
    await flushPromises();
    expect(fetch.mock.calls[1]?.[0]).toBe(`/admin/api/chat/recalls/${encodeURIComponent(conversation)}/kept`);
    expect(wrapper.get('.recall-detail').text()).toContain('回收者（actor）');
    expect(wrapper.get('.recall-detail time').attributes('datetime')).toBe(recorded.recall.recalled_at);
    expect(wrapper.get('pre').text()).toContain(original);
    expect(wrapper.find('img').exists()).toBe(false);
    await wrapper.findAll('nav button')[1]!.trigger('click');
    await flushPromises();
    expect(fetch.mock.calls[2]?.[0]).toContain('before=9');
    expect(wrapper.text()).toContain('本机未保留');
    expect(wrapper.find('pre').exists()).toBe(false);
    wrapper.unmount();
  });

  it('keeps a redacted selection when a previous original arrives late', async () => {
    const late = deferred<Response>();
    vi.stubGlobal('fetch', vi.fn(async (url: string) => {
      if (url.endsWith('/kept')) return late.promise;
      if (url.endsWith('/redacted')) return json({ ...remote, original: null });
      return json({ items: [recorded, remote], next_before: null });
    }));
    const wrapper = await open();
    const buttons = wrapper.findAll('.recall-record');
    await buttons[0]!.trigger('click');
    await buttons[1]!.trigger('click');
    await flushPromises();
    late.resolve(json({ ...recorded, original: { content: original } satisfies AdminChatRecall['original'] }));
    await flushPromises();
    expect(wrapper.get('.recall-detail').text()).toContain('此服务器仅保留撤回记录，原文已抹除。');
    expect(wrapper.get('.recall-detail').text()).toContain('已撤回');
    expect(wrapper.text()).not.toContain(original);
    wrapper.unmount();
  });
});
