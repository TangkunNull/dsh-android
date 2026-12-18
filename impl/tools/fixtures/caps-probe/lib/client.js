// 探针插件：只用本轮新增的四类能力 + IR 扩展，用来在真 harness 上验证
// 「导出结果里真的有对应节点与事件 id」。
import * as React from 'react';

export const apply = (ctx) => {
  const clipboard = ctx.get('clipboard');
  const files = ctx.get('workspaceFiles');
  const uiSession = ctx.get('uiSession');
  const uiWorkspace = ctx.get('uiWorkspace');

  ctx.slots.register({ name: 'app.status', id: 'caps-probe' }, function CapsProbe() {
    const [note, setNote] = React.useState('');
    const [items, setItems] = React.useState(['甲', '乙', '丙']);
    return React.createElement('div', { style: { display: 'flex', flexDirection: 'column', gap: 6 } },
      React.createElement('span', null, `session=${uiSession?.id ?? 'null'} workspace=${uiWorkspace?.name ?? 'null'} files=${files?.available ? 'yes' : 'no'} clip=${clipboard?.limitBytes ?? 0}`),
      React.createElement('textarea', {
        value: note,
        rows: 3,
        placeholder: '说点什么',
        'data-test': 'note',
        onInput: (e) => setNote(e.target.value),
      }),
      React.createElement('div', { style: { display: 'flex', flexDirection: 'column' } },
        items.map((label, i) => React.createElement('div', {
          key: label,
          'data-index': i,
          onDragStart: () => {},
          onDrop: (e) => {
            const from = e.fromIndex;
            const to = e.toIndex;
            if (from == null || to == null) return;
            setItems((cur) => {
              const next = [...cur];
              const [moved] = next.splice(from, 1);
              next.splice(to, 0, moved);
              return next;
            });
          },
        }, label))),
      React.createElement('iframe', { src: 'https://example.com/embed', style: { height: 40 } }),
    );
  });
};
