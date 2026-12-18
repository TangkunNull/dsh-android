// 一个最小 npm registry：测试与端到端脚本共用。
//
// 它不是「假的 HTTP」：真的监听 127.0.0.1、真的返回 packument 与 .tgz，客户端
// 走的是和 npmmirror 一样的代码路径。内置安装器最可能坏在真字节上（gzip 头、
// tar 的 512 字节对齐、integrity 的 base64），桩掉传输层就只能测到自己写的那
// 半个协议。

import http from 'node:http';
import zlib from 'node:zlib';
import { createHash } from 'node:crypto';

/** 八进制字段，宽度含结尾 NUL。 */
function octal(value, width) {
  return `${value.toString(8).padStart(width - 1, '0')}\0`;
}

/** 一个 512 字节的 tar header。 */
function header({ name, size = 0, type = '0', linkname = '' }) {
  const buf = Buffer.alloc(512);
  buf.write(name, 0, 100, 'utf8');
  buf.write(octal(0o644, 8), 100, 8, 'ascii');      // mode
  buf.write(octal(0, 8), 108, 8, 'ascii');           // uid
  buf.write(octal(0, 8), 116, 8, 'ascii');           // gid
  buf.write(octal(size, 12), 124, 12, 'ascii');      // size
  buf.write(octal(0, 12), 136, 12, 'ascii');         // mtime
  buf.write('        ', 148, 8, 'ascii');            // checksum 占位（8 个空格）
  buf.write(type, 156, 1, 'ascii');
  buf.write(linkname, 157, 100, 'utf8');
  buf.write('ustar\0', 257, 6, 'ascii');
  buf.write('00', 263, 2, 'ascii');
  let sum = 0;
  for (const byte of buf) sum += byte;
  buf.write(`${sum.toString(8).padStart(6, '0')}\0 `, 148, 8, 'ascii');
  return buf;
}

function pad(body) {
  const rest = body.length % 512;
  return rest === 0 ? Buffer.alloc(0) : Buffer.alloc(512 - rest);
}

/** pax 的 `len key=value\n` 记录。长度位包含它自己，所以迭代到稳定。 */
function paxRecord(key, value) {
  const text = `${key}=${value}\n`;
  let len = Buffer.byteLength(text) + String(Buffer.byteLength(text)).length + 1;
  for (let i = 0; i < 3; i += 1) {
    const candidate = `${len} ${text}`;
    if (Buffer.byteLength(candidate) === len) return candidate;
    len = Buffer.byteLength(candidate);
  }
  return `${len} ${text}`;
}

/**
 * 打一个 tar（不含 gzip）。
 *
 * @param {Array<{name: string, content?: string, type?: string, linkname?: string}>} entries
 * @returns {Buffer}
 */
export function buildTar(entries) {
  const blocks = [];
  for (const entry of entries) {
    let name = entry.name;
    if (name.length > 100) {
      // 长名字走 pax：npm 的 node-tar 对超过 100 字节的路径就是这么做的。
      const record = Buffer.from(paxRecord('path', name), 'utf8');
      blocks.push(header({ name: 'PaxHeader', size: record.length, type: 'x' }), record, pad(record));
      name = name.slice(0, 100);
    }
    if (entry.type === '2' || entry.type === '1') {
      blocks.push(header({ name, size: 0, type: entry.type, linkname: entry.linkname ?? '' }));
      continue;
    }
    const body = Buffer.from(entry.content ?? '', 'utf8');
    blocks.push(header({ name, size: body.length, type: entry.type ?? '0' }), body, pad(body));
  }
  blocks.push(Buffer.alloc(1024)); // 两个零块 = 结束
  return Buffer.concat(blocks);
}

/**
 * 一个 npm 包：package.json + index.js（+ 额外文件），路径带 `package/` 前缀
 * （registry 的约定，安装器会把这个前缀剥掉）。
 *
 * @param {object} manifest
 * @param {Record<string, string>} [extraFiles]
 * @returns {Buffer} 未压缩的 tar
 */
export function buildPackage(manifest, extraFiles = {}) {
  const files = {
    'package.json': JSON.stringify(manifest, null, 2),
    'index.js': 'module.exports = 42;\n',
    ...extraFiles,
  };
  return buildTar(Object.entries(files).map(([name, content]) => ({ name: `package/${name}`, content })));
}

/**
 * 起一个 registry。
 *
 * @param {Array<{name: string, version: string, dependencies?: object,
 *                optionalDependencies?: object, peerDependencies?: object,
 *                scripts?: object, gypfile?: boolean, files?: object,
 *                manifestExtra?: object, tar?: Buffer, integrity?: string}>} definitions
 *        `tar` 是**未压缩**的 tar（会在这里 gzip）；`integrity` 覆盖默认的 sha512；
 *        `manifestExtra` 合并进 manifest（例如 `dsh.bundle`）
 * @param {object} [options]
 * @param {number} [options.port] 0 = 随机
 * @returns {Promise<{url: string, requests: string[], close: Function}>}
 */
export async function startRegistry(definitions, { port = 0 } = {}) {
  const byName = new Map();
  for (const def of definitions) {
    if (!byName.has(def.name)) byName.set(def.name, new Map());
    const manifest = {
      name: def.name,
      version: def.version,
      main: 'index.js',
      ...(def.dependencies ? { dependencies: def.dependencies } : {}),
      ...(def.optionalDependencies ? { optionalDependencies: def.optionalDependencies } : {}),
      ...(def.peerDependencies ? { peerDependencies: def.peerDependencies } : {}),
      ...(def.scripts ? { scripts: def.scripts } : {}),
      ...(def.gypfile ? { gypfile: true } : {}),
      ...(def.manifestExtra ?? {}),
    };
    // npm 给的是 .tgz：tar 先 gzip。测试里也照这个来，否则解包只测到 tar 那一半。
    const tar = zlib.gzipSync(def.tar ?? buildPackage(manifest, def.files));
    byName.get(def.name).set(def.version, { manifest, tar, integrityOverride: def.integrity });
  }

  const requests = [];
  const server = http.createServer((req, res) => {
    const url = decodeURIComponent(req.url ?? '/');
    requests.push(url);

    if (url.startsWith('/tarballs/')) {
      // /tarballs/<name>/<version>.tgz（scoped 名字里有 /，所以按最后一段取版本）
      const version = url.slice(url.lastIndexOf('/') + 1).replace(/\.tgz$/, '');
      const name = url.slice('/tarballs/'.length, url.lastIndexOf('/'));
      const hit = byName.get(name)?.get(version);
      if (!hit) { res.statusCode = 404; res.end('no tarball'); return; }
      res.setHeader('content-type', 'application/octet-stream');
      res.end(hit.tar);
      return;
    }

    const name = url.slice(1);
    const versions = byName.get(name);
    if (!versions) { res.statusCode = 404; res.end('no packument'); return; }
    const base = `http://127.0.0.1:${server.address().port}`;
    const packument = { name, 'dist-tags': { latest: [...versions.keys()].at(-1) }, versions: {} };
    for (const [version, hit] of versions) {
      packument.versions[version] = {
        ...hit.manifest,
        dist: {
          tarball: `${base}/tarballs/${name}/${version}.tgz`,
          integrity: hit.integrityOverride
            ?? `sha512-${createHash('sha512').update(hit.tar).digest('base64')}`,
          shasum: createHash('sha1').update(hit.tar).digest('hex'),
        },
      };
    }
    res.setHeader('content-type', 'application/json');
    res.end(JSON.stringify(packument));
  });

  await new Promise((resolve) => server.listen(port, '127.0.0.1', resolve));
  return {
    url: `http://127.0.0.1:${server.address().port}/`,
    requests,
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}
