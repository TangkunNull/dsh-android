// 诊断：对指定插件打出每个插槽条目的 meta 形状与 inject() 的返回值，
// 用来定位「组件读哪个字段、该字段该由谁给」。
// 用法：node tools/diag-entry.mjs <包名子串>
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { readdirSync } from 'node:fs';

const HERE = dirname(fileURLToPath(import.meta.url));
const IMPL = join(HERE, '..');
const SCOPE = join(IMPL, 'node_modules', '@deepseek-ai');
const only = process.argv[2] ?? '';

const { warmRealHostModules } = await import('../src/host/index.mjs');
const { loadPluginAsync } = await import('../src/plugin.mjs');
await warmRealHostModules();

for (const name of readdirSync(SCOPE).filter((d) => d.startsWith('dsh-client-ui-')).sort()) {
  if (only && !name.includes(only)) continue;
  const plugin = await loadPluginAsync(join(SCOPE, name));
  console.log(`\n### ${name}  errors=${plugin.errors.length ? JSON.stringify(plugin.errors.map((e) => String(e.message).slice(0, 80))) : 0}`);
  for (const slotName of plugin.slots.names()) {
    for (const entry of plugin.slots.list(slotName)) {
      const meta = entry.meta ?? {};
      const compName = entry.Component?.name ?? '?';
      const injectShape = typeof meta.inject === 'function' ? (() => {
        try { return JSON.stringify(meta.inject('dev', {}), (_k, v) => typeof v === 'function' ? 'fn' : v)?.slice(0, 400); }
        catch (e) { return `THROW: ${String(e.message).slice(0, 120)}`; }
      })() : null;
      const storeShape = meta.store ? Object.keys(meta.store).join(',') : null;
      const storeSnap = meta.store?.getSnapshot ? JSON.stringify(meta.store.getSnapshot(), (_k, v) => typeof v === 'function' ? 'fn' : v)?.slice(0, 300) : null;
      console.log(`  [${slotName}] comp=${compName} metaKeys=[${Object.keys(meta).join(',')}]`);
      if (injectShape) console.log(`    inject('dev') -> ${injectShape}`);
      if (storeShape) console.log(`    meta.store keys=[${storeShape}] snapshot=${storeSnap}`);
    }
  }
}
