/**
 * WebDAV 冒烟测试（本地，无需真实 NAS）：起一个最小 WebDAV 服务端，
 * 用真实的 WebDavFileSystem 走 PROPFIND 列表与 Range 读取，验证图片字节链路。
 */
import { createServer, Server } from 'node:http';
import { InetAddress } from 'node:net';
import { WebDavFileSystem } from '../../entry/src/main/ets/data/fs/WebDavFileSystem';

const IMAGE_BYTES: Buffer = Buffer.from(Array.from({ length: 4096 }, (_v, i) => i % 256));
const TEXT_BYTES: Buffer = Buffer.from('hello tomato', 'utf8');

const CN_DIR: string = '/dav/%E7%9B%B8%E5%86%8C';
const CN2_DIR: string = '/dav/%E5%90%8C%E5%90%8D';

function multistatus(entries: string[]): string {
  return `<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">${entries.join('')}</D:multistatus>`;
}

function collection(href: string): string {
  return `<D:response><D:href>${href}</D:href><D:propstat><D:prop>` +
    `<D:resourcetype><D:collection/></D:resourcetype>` +
    `<D:getlastmodified>Tue, 02 Jan 2024 03:04:05 GMT</D:getlastmodified>` +
    `</D:prop></D:propstat></D:response>`;
}

function file(href: string, size: number): string {
  return `<D:response><D:href>${href}</D:href><D:propstat><D:prop>` +
    `<D:resourcetype/><D:getcontentlength>${size}</D:getcontentlength>` +
    `<D:getlastmodified>Wed, 03 Jan 2024 04:05:06 GMT</D:getlastmodified>` +
    `</D:prop></D:propstat></D:response>`;
}

const ROOT_XML: string = multistatus([
  collection('/dav/'),
  collection('/dav/sub/'),
  collection(`${CN_DIR}/`),
  file('/dav/photo.jpg', IMAGE_BYTES.length),
  file('/dav/note.txt', TEXT_BYTES.length)
]);

// 子目录与父目录同名（ASCII）：不应把真实子目录误当作“自身”过滤掉
const SUB_XML: string = multistatus([
  collection('/dav/sub/'),
  collection('/dav/sub/sub/'),
  file('/dav/sub/inner.txt', TEXT_BYTES.length)
]);

// 子目录与父目录同名（中文，href 为百分号编码）：不应产生幻影同名子目录
const CN_XML: string = multistatus([
  collection(`${CN_DIR}/`),
  file(`${CN_DIR}/%E7%85%A7%E7%89%87.jpg`, IMAGE_BYTES.length)
]);

// 中文目录下真实存在同名子目录：真实条目必须保留，只过滤掉自身
const CN2_XML: string = multistatus([
  collection(`${CN2_DIR}/`),
  collection(`${CN2_DIR}/${CN2_DIR.substring('/dav/'.length)}/`),
  file(`${CN2_DIR}/inner.txt`, TEXT_BYTES.length)
]);

function absXml(origin: string): string {
  // 绝对 URI href（RFC 4918 允许）：不应产生幻影条目
  return multistatus([
    collection(`${origin}/dav/abs/`),
    collection(`${origin}/dav/abs/sub/`),
    file(`${origin}/dav/abs/img.png`, IMAGE_BYTES.length)
  ]);
}

function bodyOf(path: string): Buffer {
  if (path.endsWith('photo.jpg') || path.endsWith('img.png') || path.endsWith('%E7%85%A7%E7%89%87.jpg')) {
    return IMAGE_BYTES;
  }
  if (path.endsWith('note.txt') || path.endsWith('inner.txt')) {
    return TEXT_BYTES;
  }
  return Buffer.alloc(0);
}

function propfindXml(pathname: string, origin: string): string | null {
  if (pathname === '/dav' || pathname === '/dav/') {
    return ROOT_XML;
  }
  if (pathname === '/dav/sub') {
    return SUB_XML;
  }
  if (pathname === CN_DIR) {
    return CN_XML;
  }
  if (pathname === CN2_DIR) {
    return CN2_XML;
  }
  if (pathname === '/dav/abs') {
    return absXml(origin);
  }
  return null;
}

let origin: string = 'http://127.0.0.1';

const server: Server = createServer((req, res) => {
  const url = new URL(req.url === undefined ? '/' : req.url, 'http://127.0.0.1');
  if (req.method === 'PROPFIND') {
    const xml: string | null = propfindXml(url.pathname, origin);
    if (xml === null) {
      res.writeHead(404, { 'Content-Type': 'text/plain' });
      res.end('not found');
      return;
    }
    res.writeHead(207, { 'Content-Type': 'application/xml; charset=utf-8' });
    res.end(xml);
    return;
  }
  const body = bodyOf(url.pathname);
  const range = req.headers.range;
  if (typeof range === 'string') {
    const match = /bytes=(\d+)-(\d*)/.exec(range);
    if (match !== null) {
      const start = Number(match[1]);
      const end = match[2].length > 0 ? Math.min(Number(match[2]), body.length - 1) : body.length - 1;
      const slice = body.subarray(start, end + 1);
      res.writeHead(206, {
        'Content-Type': 'application/octet-stream',
        'Content-Length': slice.length,
        'Content-Range': `bytes ${start}-${end}/${body.length}`
      });
      res.end(slice);
      return;
    }
  }
  res.writeHead(200, { 'Content-Type': 'application/octet-stream', 'Content-Length': body.length });
  res.end(body);
});

await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', () => resolve()));
const address = server.address();
const port = typeof address === 'object' && address !== null ? address.port : 0;
origin = `http://127.0.0.1:${port}`;
console.log(`本地 WebDAV 测试服务: ${origin}/dav`);

const client = new WebDavFileSystem(`${origin}/dav`, 'user', 'pass');
let failed = 0;
function check(name: string, ok: boolean, detail?: string): void {
  console.log(`${ok ? 'PASS' : 'FAIL'} ${name}${detail === undefined ? '' : ' — ' + detail}`);
  if (!ok) {
    failed++;
  }
}

try {
  const entries = await client.list('/');
  const names = entries.map((e) => `${e.name}${e.isDirectory ? '/' : ''}`).sort();
  check('PROPFIND 列表', names.join(',') === 'note.txt,photo.jpg,sub/,相册/', names.join(','));
  const photo = entries.find((e) => e.name === 'photo.jpg');
  check('文件大小解析', photo !== undefined && photo.size === 4096, `size=${photo === undefined ? 'n/a' : photo.size}`);

  // 同名子目录（ASCII）：list 不能把真实子目录当作自身条目丢弃
  const sub = await client.list('/sub/');
  const subNames = sub.map((e) => `${e.name}${e.isDirectory ? '/' : ''}`).sort();
  check('同名子目录保留', subNames.join(',') === 'inner.txt,sub/', subNames.join(','));
  const subChild = sub.find((e) => e.isDirectory);
  check('同名子目录路径正确', subChild !== undefined && subChild.path === '/sub/sub/',
    subChild === undefined ? 'n/a' : subChild.path);

  // 中文目录（href 百分号编码）：不能出现与自身同名的幻影子目录
  const cn = await client.list('/相册/');
  check('中文目录无幻影自条目', cn.length === 1 && cn[0].name === '照片.jpg',
    cn.map((e) => e.name).join(','));
  check('中文文件路径正确', cn.length === 1 && cn[0].path === '/相册/照片.jpg',
    cn.length === 1 ? cn[0].path : 'n/a');

  // 中文目录下真实存在同名子目录：保留真实子目录
  const cn2 = await client.list('/同名/');
  const cn2Names = cn2.map((e) => `${e.name}${e.isDirectory ? '/' : ''}`).sort();
  check('中文同名子目录保留', cn2Names.join(',') === 'inner.txt,同名/', cn2Names.join(','));
  const cn2Child = cn2.find((e) => e.isDirectory);
  check('中文同名子目录路径正确', cn2Child !== undefined && cn2Child.path === '/同名/同名/',
    cn2Child === undefined ? 'n/a' : cn2Child.path);

  // 绝对 URI href：不能出现幻影条目
  const abs = await client.list('/abs/');
  const absNames = abs.map((e) => `${e.name}${e.isDirectory ? '/' : ''}`).sort();
  check('绝对 URI href 无幻影条目', absNames.join(',') === 'img.png,sub/', absNames.join(','));

  const head = await client.readRange('/photo.jpg', 0, 1024);
  check('Range 首块 1024 字节', head.byteLength === 1024, `len=${head.byteLength}`);
  check('Range 首块内容正确', Buffer.from(head).equals(IMAGE_BYTES.subarray(0, 1024)));

  const middle = await client.readRange('/photo.jpg', 1024, 512);
  check('Range 中段内容正确', Buffer.from(middle).equals(IMAGE_BYTES.subarray(1024, 1536)));

  // 模拟 FileRepository.readDocument 的分块读取（图片/文档共用）
  const chunks: Buffer[] = [];
  let offset = 0;
  while (offset < photo!.size) {
    const want = Math.min(512 * 1024, photo!.size - offset);
    const buffer = await client.readRange('/photo.jpg', offset, want);
    if (buffer.byteLength === 0) {
      break;
    }
    chunks.push(Buffer.from(buffer));
    offset += buffer.byteLength;
    if (buffer.byteLength < want) {
      break;
    }
  }
  const merged = Buffer.concat(chunks);
  check('分块读取完整图片', merged.length === 4096 && merged.equals(IMAGE_BYTES), `len=${merged.length}`);
} catch (error) {
  console.log('FAIL 异常:', error instanceof Error ? error.message : String(error));
  failed++;
}

await client.close();
server.close();
console.log(failed === 0 ? '\nSMOKE_RESULT: PASS' : `\nSMOKE_RESULT: FAIL (${failed})`);
if (failed > 0) {
  process.exitCode = 1;
}
