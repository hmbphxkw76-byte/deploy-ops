#!/usr/bin/env node
/**
 * strata-cloud-default — 让 Strata 桌面版在 Windows 上默认使用云端 API 模型。
 *
 * 背景：Strata 0.2.x 没有「全局默认模型」开关；聊天按会话记住模型选择，
 * remoteModel=null 表示用本机引擎。本脚本对安装目录做三处小改动，使新聊天
 * 默认走某个已配置好的云服务商模型，并顺手修掉两个会导致启动卡死的坑：
 *   1) 前端入口包：初始选择 + 会话回退改为云模型；启动引导超时 8s→30s；
 *   2) 硬件探测：并发去重 + 缓存 TTL 30s→5min（冷启动不再打出探测风暴）；
 *   3) 静态服务：.js 资源 no-cache，避免入口与懒加载 chunk 各加载一份 bundle
 *      形成两个 store 实例（界面卡在「正在连接本地引擎…」骨架屏）。
 *
 * 用法（幂等，可重复运行）：
 *   node scripts/strata-cloud-default.mjs [--home <Strata 安装目录>] [--dry-run]
 *   node scripts/strata-cloud-default.mjs --restore
 *
 * 参数：
 *   --home <dir>        Strata 安装目录，默认 %LOCALAPPDATA%\Programs\Strata
 *   --connection-id <id> 云服务商连接 id，默认读取 ~/.strata/data/model-providers.json 的第一个连接
 *   --model-id <id>     模型 id，默认 moonshotai/kimi-k3.1-pro（不存在则取该连接第一个模型）
 *   --dry-run           只检查不写文件
 *   --restore           从 .bak 还原全部补丁
 *
 * 说明：脚本按「特征字符串」定位替换点，仅保证对已验证过的版本生效
 * （当前 0.2.23 / 包 index-BY_zgtrw.js）。版本更新后如特征失效，脚本会
 * 明确报出未匹配的目标；此时按 windows-strata-cloud-default.md 第 7 章
 * 用 sourcemap 重新取得特征串后再改本文件的 PATCHES。
 */
import { readFileSync, writeFileSync, existsSync, readdirSync, copyFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { homedir } from 'node:os';

const LEGACY_BAK = '.strata-default-remote.bak'; // 早期手工补丁留下的备份后缀
const BAK = '.strata-cloud-default.bak';

function parseArgs(argv) {
  const out = {};
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--home') out.home = argv[++i];
    else if (a === '--connection-id') out.connectionId = argv[++i];
    else if (a === '--model-id') out.modelId = argv[++i];
    else if (a === '--dry-run') out.dryRun = true;
    else if (a === '--restore') out.restore = true;
    else if (a === '--help' || a === '-h') out.help = true;
    else throw new Error(`未知参数：${a}`);
  }
  return out;
}

function usage() {
  console.log(`strata-cloud-default — Strata 默认云模型补丁（Windows）

用法：
  node scripts/strata-cloud-default.mjs [选项]
  node scripts/strata-cloud-default.mjs --restore

选项：
  --home <dir>          Strata 安装目录（默认 %LOCALAPPDATA%\\Programs\\Strata）
  --connection-id <id>  云服务商连接 id（默认取 model-providers.json 第一条）
  --model-id <id>      模型 id（默认 moonshotai/kimi-k3.1-pro）
  --dry-run            只检查不写文件
  --restore            从备份还原
  -h, --help           显示本帮助`);
}

const args = parseArgs(process.argv.slice(2));
if (args.help) { usage(); process.exit(0); }

const HOME = args.home ?? join(process.env.LOCALAPPDATA ?? '', 'Programs', 'Strata');
const DATA = join(homedir(), '.strata');
const ASSETS = join(HOME, 'host', 'dist', 'assets');

function fail(msg) { console.error(`✗ ${msg}`); process.exit(1); }
function ok(msg) { console.log(`✓ ${msg}`); }
function info(msg) { console.log(`  ${msg}`); }

/* --------------------------------------------------------------- 目标发现 --- */

function readVersion() {
  try { return JSON.parse(readFileSync(join(HOME, 'host', 'package.json'), 'utf8')).version ?? '?'; }
  catch { return '?'; }
}

function findEntryFile() {
  if (!existsSync(ASSETS)) fail(`找不到资源目录：${ASSETS}`);
  const candidates = readdirSync(ASSETS)
    .filter(f => /^index-.*\.js$/.test(f) && !f.endsWith('.bak') && !f.endsWith('.map'))
    .map(f => ({ f, size: statSync(join(ASSETS, f)).size }))
    .sort((a, b) => b.size - a.size);
  if (candidates.length === 0) fail(`在 ${ASSETS} 中找不到入口 index-*.js`);
  if (candidates.length > 1) info(`发现多个候选入口，取最大者：${candidates.map(c => `${c.f}(${c.size})`).join(', ')}`);
  return join(ASSETS, candidates[0].f);
}

function pickProvider() {
  const file = join(DATA, 'data', 'model-providers.json');
  if (!existsSync(file)) fail(`找不到云服务商配置：${file}（请先在 Strata 设置里添加提供商）`);
  let list;
  try { list = JSON.parse(readFileSync(file, 'utf8')); } catch (e) { fail(`解析失败：${file}（${e.message}）`); }
  if (!Array.isArray(list) || list.length === 0) fail('model-providers.json 为空，请先在 Strata 设置里添加提供商');
  const first = list[0];
  const connectionId = args.connectionId ?? first.id;
  const conn = list.find(c => c.id === connectionId);
  if (!conn) fail(`找不到连接 id：${connectionId}`);
  let modelId = args.modelId;
  if (!modelId) {
    modelId = (conn.models ?? []).some(m => m.id === 'moonshotai/kimi-k3.1-pro')
      ? 'moonshotai/kimi-k3.1-pro'
      : (conn.models ?? [])[0]?.id;
  }
  if (!modelId || !(conn.models ?? []).some(m => m.id === modelId)) {
    fail(`模型不存在于该连接：${modelId}（可选：${(conn.models ?? []).map(m => m.id).join(', ') || '无'}）`);
  }
  return { connectionId, modelId, providerName: conn.name ?? connectionId };
}

/* --------------------------------------------------------------- 补丁应用 --- */

function backupOnce(file) {
  const target = file + BAK;
  if (existsSync(target)) return target;
  copyFileSync(file, target);
  return target;
}

/** 精确替换一处文本；返回 'patched' | 'already' | 'missing'。 */
function applyText(file, from, to, dryRun) {
  const src = readFileSync(file, 'utf8');
  const count = src.split(from).length - 1;
  if (count === 0) {
    if (src.includes(to)) return 'already';
    return 'missing';
  }
  if (count > 1) fail(`${file} 中定位串出现 ${count} 次（应为 1 次），请人工确认：\n${from.slice(0, 120)}…`);
  if (dryRun) return 'patched';
  backupOnce(file);
  writeFileSync(file, src.replace(from, to));
  return 'patched';
}

/** 正则替换（用于去掉 index.html 里可能存在的缓存查询串）。 */
function applyRegex(file, regex, to, dryRun, alreadyRegex) {
  const src = readFileSync(file, 'utf8');
  if (regex.test(src)) {
    if (dryRun) return 'patched';
    backupOnce(file);
    writeFileSync(file, src.replace(regex, to));
    return 'patched';
  }
  return alreadyRegex && alreadyRegex.test(src) ? 'already' : 'missing';
}

function restoreTarget(file, label) {
  for (const suffix of [BAK, LEGACY_BAK]) {
    const bak = file + suffix;
    if (existsSync(bak)) {
      copyFileSync(bak, file);
      ok(`${label}：已从 ${suffix} 还原`);
      return true;
    }
  }
  info(`${label}：没有找到备份（${BAK} / ${LEGACY_BAK}），跳过`);
  return false;
}

/* --------------------------------------------------------------- 主流程 --- */

const VERSION = readVersion();
console.log(`Strata 安装目录：${HOME}（版本 ${VERSION}）`);

const entryFile = findEntryFile();
const hwFile = join(HOME, 'host', 'server', 'hardware.mjs');
const srvFile = join(HOME, 'host', 'server', 'index.mjs');
const htmlFile = join(HOME, 'host', 'dist', 'index.html');

if (args.restore) {
  console.log('\n还原模式：');
  restoreTarget(entryFile, '前端入口包');
  restoreTarget(hwFile, '硬件探测');
  restoreTarget(srvFile, '静态服务');
  restoreTarget(htmlFile, 'index.html');
  console.log('\n还原完成。完全退出 Strata 再启动即可。');
  process.exit(0);
}

for (const f of [hwFile, srvFile, htmlFile]) if (!existsSync(f)) fail(`缺少文件：${f}`);
const { connectionId, modelId, providerName } = pickProvider();
const sel = `{connectionId:"${connectionId}",modelId:"${modelId}"}`;
console.log(`默认云模型：${providerName} / ${modelId}（连接 ${connectionId}）`);

if (args.dryRun) console.log('\n预演模式（不写文件）：');

const tasks = [
  ['前端入口包 · 初始选择', entryFile,
    'providers:null,remoteModel:null,',
    `providers:null,remoteModel:${sel},`],
  ['前端入口包 · 会话回退', entryFile,
    'const r=A.sessions.find(h=>h.id===A.activeSession)?.preferences?.remoteModel??null;',
    `const r=(h=>h&&h.preferences&&"remoteModel"in h.preferences?h.preferences.remoteModel:${sel})(A.sessions.find(h=>h.id===A.activeSession));`],
  ['前端入口包 · 引导超时', entryFile,
    'const _m={timeoutMs:8e3,tries:3,backoffMs:400};',
    'const _m={timeoutMs:3e4,tries:3,backoffMs:400};'],
  ['硬件探测 · 并发去重+TTL', hwFile,
    'export async function detect({ force = false } = {}) {\n  if (!force && cached && Date.now() - cachedAt < 30_000) return cached;\n',
    'let detectInFlight = null;\n' +
    '/** Concurrent callers share one probe pass; a forced call still bypasses the cache when it starts. */\n' +
    'export function detect({ force = false } = {}) {\n' +
    '  if (!force && cached && Date.now() - cachedAt < 300_000) return Promise.resolve(cached);\n' +
    '  if (!force && detectInFlight) return detectInFlight;\n' +
    '  detectInFlight = detectSlow(force).finally(() => { detectInFlight = null; });\n' +
    '  return detectInFlight;\n' +
    '}\n' +
    'async function detectSlow({ force = false } = {}) {\n' +
    '  if (!force && cached && Date.now() - cachedAt < 300_000) return cached;\n'],
  ['静态服务 · JS no-cache', srvFile,
    "  const headers={'content-type':type,'cache-control':file.endsWith('index.html')?'no-store':'public, max-age=3600','accept-ranges':'bytes'};",
    '  // JS is revalidated every load: the app script and its lazy chunks import each other by URL, and a stale cached copy would load a second module instance (a second store) beside the entry.\n' +
    "  const cacheControl = file.endsWith('index.html') ? 'no-store' : extname(file) === '.js' ? 'no-cache' : 'public, max-age=3600';\n" +
    "  const headers={'content-type':type,'cache-control':cacheControl,'accept-ranges':'bytes'};"],
];

let missing = 0;
console.log('');
for (const [label, file, from, to] of tasks) {
  const state = applyText(file, from, to, args.dryRun);
  if (state === 'patched') ok(`${label}：${args.dryRun ? '待写入' : '已写入'}`);
  else if (state === 'already') info(`${label}：已是补丁后状态，跳过`);
  else { console.error(`✗ ${label}：在 ${file} 中找不到定位串（版本不匹配？见手册第 7 章）`); missing++; }
}

// index.html：统一入口 URL（去掉历史遗留的 ?v= 查询串，避免双实例）。
const htmlState = applyRegex(
  htmlFile,
  /(<script type="module" crossorigin src="\/assets\/index-[^"]+)\?v=[^"]+("><\/script>)/,
  '$1$2',
  args.dryRun,
  /<script type="module" crossorigin src="\/assets\/index-[^"]+"><\/script>/,
);
if (htmlState === 'patched') ok('index.html · 入口 URL：已去掉查询串');
else if (htmlState === 'already') info('index.html · 入口 URL：无查询串，跳过');
else { console.error(`✗ index.html · 入口 URL：未找到脚本标签（${htmlFile}）`); missing++; }

if (missing > 0) {
  console.error(`\n有 ${missing} 处定位失败：当前版本的压缩产物与脚本内置特征不一致。`);
  console.error('请按 windows-strata-cloud-default.md 第 7 章从 sourcemap 重新提取特征串后再执行。');
  process.exit(1);
}

if (args.dryRun) console.log('\n预演结束：以上「待写入」项在正式运行时会生效。');
else console.log('\n补丁完成。完全退出 Strata 再启动（或在窗口内重载页面），然后按手册第 5 章验证。');
