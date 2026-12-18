// 逐插槽节点数：对指定包渲染并按插槽名打印节点数，用于回归对比。
// 用法：node tools/diag-slot-nodes.mjs <包名子串...>
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { readdirSync } from 'node:fs';

const HERE = dirname(fileURLToPath(import.meta.url));
const IMPL = join(HERE, '..');
const SCOPE = join(IMPL, 'node_modules', '@deepseek-ai');
const onlys = process.argv.slice(2);

const { warmRealHostModules } = await import('../src/host/index.mjs');
const { loadPluginAsync } = await import('../src/plugin.mjs');
const { exportSlots } = await import('../src/export-slots.mjs');
await warmRealHostModules();

function countNodes(node) {
  if (Array.isArray(node)) return node.reduce((a, n) => a + countNodes(n), 0);
  if (!node || typeof node !== 'object') return 0;
  let n = 1;
  for (const c of node.children || []) n += countNodes(c);
  return n;
}

for (const name of readdirSync(SCOPE).filter((d) => d.startsWith('dsh-client-ui-')).sort()) {
  if (onlys.length && !onlys.some((o) => name.includes(o))) continue;
  const plugin = await loadPluginAsync(join(SCOPE, name));
  if (!plugin.slots.count()) continue;
  const bundle = await exportSlots(plugin, { frames: 1 });
  const parts = Object.entries(bundle.slots).map(([k, v]) => `${k}=${countNodes(v)}`);
  console.log(`${name.replace('dsh-client-ui-', '')}:  ${parts.join('  ')}`);
}
