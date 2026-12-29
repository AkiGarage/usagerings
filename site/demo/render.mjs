#!/usr/bin/env node
/**
 * render.mjs
 *
 * Renders site/demo/index.html deterministically via headless Chromium + ffmpeg.
 *
 * Modes:
 *   1. Keyframe stills:
 *      node site/demo/render.mjs --site-dir=site --stills-dir=<dir> --times=0,1.5,3,5.1,7,10,11.5,14
 *   2. Full 15.0s 60fps MP4 (900 frames, 1080x1440, H.264 yuv420p, faststart, silent, no metadata):
 *      node site/demo/render.mjs --site-dir=site --out=<path.mp4>
 *
 * Optional flags:
 *   --playwright=<module-path>   Path to playwright or playwright-core (or PLAYWRIGHT_MODULE env)
 *   --chromium=<executable>      Chromium executable path (or CHROMIUM_EXECUTABLE env)
 *   --fps=60                     Frames per second (default: 60)
 *   --duration=15                Duration in seconds (default: 15)
 *   --crf=16                     x264 CRF quality (default: 16)
 */

import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { spawn } from 'node:child_process';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);

// ---------- CLI args ----------
const opts = {
  siteDir: null,
  outMp4: null,
  stillsDir: null,
  times: null,
  playwrightModule: process.env.PLAYWRIGHT_MODULE || null,
  chromiumExecutable: process.env.CHROMIUM_EXECUTABLE || null,
  fps: 60,
  duration: 15,
  crf: 16,
};

for (const arg of process.argv.slice(2)) {
  if (arg.startsWith('--site-dir=')) opts.siteDir = arg.slice('--site-dir='.length);
  else if (arg.startsWith('--out=')) opts.outMp4 = arg.slice('--out='.length);
  else if (arg.startsWith('--stills-dir=')) opts.stillsDir = arg.slice('--stills-dir='.length);
  else if (arg.startsWith('--times=')) {
    opts.times = arg
      .slice('--times='.length)
      .split(',')
      .map((s) => parseFloat(s.trim()))
      .filter((v) => Number.isFinite(v));
  } else if (arg.startsWith('--playwright=')) opts.playwrightModule = arg.slice('--playwright='.length);
  else if (arg.startsWith('--chromium=')) opts.chromiumExecutable = arg.slice('--chromium='.length);
  else if (arg.startsWith('--fps=')) opts.fps = parseInt(arg.slice('--fps='.length), 10);
  else if (arg.startsWith('--duration=')) opts.duration = parseFloat(arg.slice('--duration='.length));
  else if (arg.startsWith('--crf=')) opts.crf = parseInt(arg.slice('--crf='.length), 10);
  else if (arg === '-h' || arg === '--help') {
    console.log('Usage: node render.mjs --site-dir=<site> (--out=<mp4> | --stills-dir=<dir> --times=0,1.5,...) [--playwright=<path>]');
    process.exit(0);
  }
}

if (!opts.siteDir || (!opts.outMp4 && !opts.stillsDir)) {
  console.error('Error: --site-dir and either --out or --stills-dir are required.');
  process.exit(2);
}

const siteDir = path.resolve(opts.siteDir);
if (!fs.existsSync(path.join(siteDir, 'demo', 'index.html'))) {
  console.error(`Error: demo/index.html not found under ${siteDir}`);
  process.exit(2);
}

// ---------- Playwright & Chromium resolution ----------
function loadPlaywright(explicitPath) {
  const candidates = [explicitPath, 'playwright', 'playwright-core'].filter(Boolean);
  for (const cand of candidates) {
    try {
      const mod = require(cand);
      if (mod && mod.chromium) return { chromium: mod.chromium, source: cand };
    } catch {
      // try next
    }
  }
  throw new Error('Could not resolve playwright or playwright-core. Pass --playwright=<path> or set PLAYWRIGHT_MODULE.');
}

function findChromiumExecutable(explicitPath) {
  if (explicitPath && fs.existsSync(explicitPath)) return explicitPath;
  const cacheDir = path.join(os.homedir(), 'Library', 'Caches', 'ms-playwright');
  if (!fs.existsSync(cacheDir)) return undefined;

  const dirs = fs
    .readdirSync(cacheDir)
    .filter((d) => /^chromium_headless_shell-\d+$/.test(d) || /^chromium-\d+$/.test(d))
    .sort((a, b) => {
      const revA = parseInt(a.split('-').pop(), 10) || 0;
      const revB = parseInt(b.split('-').pop(), 10) || 0;
      if (revB !== revA) return revB - revA;
      const hsA = a.startsWith('chromium_headless_shell') ? 1 : 0;
      const hsB = b.startsWith('chromium_headless_shell') ? 1 : 0;
      return hsB - hsA;
    });

  const relCandidates = [
    'chrome-headless-shell-mac-arm64/chrome-headless-shell',
    'chrome-headless-shell-mac-x64/chrome-headless-shell',
    'chrome-mac-arm64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing',
    'chrome-mac/Chromium.app/Contents/MacOS/Chromium',
    'chrome-linux/chrome',
  ];

  for (const dir of dirs) {
    for (const rel of relCandidates) {
      const full = path.join(cacheDir, dir, rel);
      if (fs.existsSync(full)) return full;
    }
  }
  return undefined;
}

// ---------- Static localhost HTTP server ----------
const MIME = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.json': 'application/json; charset=utf-8',
};

function startServer(rootDir) {
  return new Promise((resolve, reject) => {
    const server = http.createServer((req, res) => {
      try {
        const parsed = new URL(req.url || '/', 'http://127.0.0.1');
        let reqPath = decodeURIComponent(parsed.pathname);
        if (reqPath.endsWith('/')) reqPath += 'index.html';
        const filePath = path.resolve(rootDir, '.' + reqPath);
        if (!filePath.startsWith(rootDir + path.sep) && filePath !== rootDir) {
          res.writeHead(403);
          res.end('Forbidden');
          return;
        }
        if (!fs.existsSync(filePath) || fs.statSync(filePath).isDirectory()) {
          res.writeHead(404);
          res.end('Not found');
          return;
        }
        const ext = path.extname(filePath).toLowerCase();
        res.writeHead(200, { 'Content-Type': MIME[ext] || 'application/octet-stream' });
        fs.createReadStream(filePath).pipe(res);
      } catch (err) {
        res.writeHead(500);
        res.end(String(err));
      }
    });
    server.on('error', reject);
    server.listen(0, '127.0.0.1', () => {
      const addr = server.address();
      resolve({ server, baseUrl: `http://127.0.0.1:${addr.port}` });
    });
  });
}

function isLocalUrl(rawUrl) {
  try {
    const u = new URL(rawUrl);
    if (u.protocol === 'data:' || u.protocol === 'blob:' || u.protocol === 'about:') return true;
    return u.hostname === '127.0.0.1' || u.hostname === 'localhost' || u.hostname === '::1';
  } catch {
    return false;
  }
}

async function renderFrame(page, t) {
  await page.evaluate(async (timeSec) => {
    window.renderAt(timeSec);
    await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));
  }, t);
  return page.screenshot({ type: 'png', animations: 'disabled' });
}

function writeChunk(stream, buf) {
  return new Promise((resolve, reject) => {
    const ok = stream.write(buf);
    if (ok) resolve();
    else {
      const onDrain = () => {
        stream.off('error', onError);
        resolve();
      };
      const onError = (err) => {
        stream.off('drain', onDrain);
        reject(err);
      };
      stream.once('drain', onDrain);
      stream.once('error', onError);
    }
  });
}

async function main() {
  const { chromium } = loadPlaywright(opts.playwrightModule);
  const executablePath = findChromiumExecutable(opts.chromiumExecutable);
  const { server, baseUrl } = await startServer(siteDir);

  let browser;
  try {
    browser = await chromium.launch({
      headless: true,
      executablePath,
      args: [
        '--disable-gpu-vsync',
        '--font-render-hinting=none',
        '--force-color-profile=srgb',
      ],
    });

    const context = await browser.newContext({
      viewport: { width: 1080, height: 1440 },
      deviceScaleFactor: 1,
      colorScheme: 'dark',
    });

    const page = await context.newPage();
    await page.route('**/*', (route) => {
      if (isLocalUrl(route.request().url())) route.continue();
      else route.abort('blockedbyclient');
    });

    const consoleErrors = [];
    page.on('console', (msg) => {
      if (msg.type() === 'error') consoleErrors.push(msg.text());
    });
    page.on('pageerror', (err) => consoleErrors.push(String(err)));

    await page.goto(`${baseUrl}/demo/index.html`, { waitUntil: 'networkidle' });
    await page.evaluate(() => document.fonts.ready);

    // Warmup frame (discarded) to avoid first-paint compositor ghosting
    await renderFrame(page, 0);
    await renderFrame(page, 0);

    if (opts.stillsDir) {
      const stillsDir = path.resolve(opts.stillsDir);
      fs.mkdirSync(stillsDir, { recursive: true });
      const times = opts.times && opts.times.length ? opts.times : [0, 1.5, 3, 5.1, 7, 10, 11.5, 14];
      for (const t of times) {
        const buf = await renderFrame(page, t);
        const label = t.toFixed(1).replace('.', '_');
        const outPath = path.join(stillsDir, `still-${label}s.png`);
        fs.writeFileSync(outPath, buf);
        console.log(`still: t=${t.toFixed(2)}s -> ${outPath}`);
      }
    }

    if (opts.outMp4) {
      const outPath = path.resolve(opts.outMp4);
      fs.mkdirSync(path.dirname(outPath), { recursive: true });
      const totalFrames = Math.round(opts.fps * opts.duration);

      const ffArgs = [
        '-y',
        '-v', 'error',
        '-f', 'image2pipe',
        '-vcodec', 'png',
        '-framerate', String(opts.fps),
        '-i', '-',
        '-frames:v', String(totalFrames),
        '-r', String(opts.fps),
        '-vsync', 'cfr',
        '-c:v', 'libx264',
        '-pix_fmt', 'yuv420p',
        '-profile:v', 'high',
        '-level', '4.1',
        '-crf', String(opts.crf),
        '-preset', 'slow',
        '-movflags', '+faststart',
        '-an',
        '-map_metadata', '-1',
        '-metadata:s:v:0', 'handler_name=',
        '-fflags', '+bitexact',
        '-flags:v', '+bitexact',
        outPath,
      ];

      const ff = spawn('ffmpeg', ffArgs, { stdio: ['pipe', 'inherit', 'pipe'] });
      let ffStderr = '';
      ff.stderr.on('data', (d) => {
        ffStderr += d.toString();
      });

      const ffExit = new Promise((resolve, reject) => {
        ff.on('error', reject);
        ff.on('close', (code) => resolve(code));
      });

      for (let i = 0; i < totalFrames; i++) {
        const t = i / opts.fps;
        const buf = await renderFrame(page, t);
        await writeChunk(ff.stdin, buf);
        if ((i + 1) % 150 === 0 || i === totalFrames - 1) {
          console.log(`rendered ${i + 1}/${totalFrames} frames (t=${t.toFixed(2)}s)`);
        }
      }
      ff.stdin.end();

      const code = await ffExit;
      if (code !== 0) {
        throw new Error(`ffmpeg exited with code ${code}: ${ffStderr}`);
      }
      console.log(`wrote MP4: ${outPath} (${totalFrames} frames @ ${opts.fps}fps)`);
    }

    if (consoleErrors.length) {
      console.error('Console errors:', consoleErrors);
      process.exitCode = 1;
    }
  } finally {
    if (browser) await browser.close();
    server.close();
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
