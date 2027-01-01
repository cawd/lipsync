// Renders background.html to background.png and background@2x.png.
// Needs Node 22+ and Google Chrome (or CHROME=/path/to/chrome). Commit the result.
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const chrome = process.env.CHROME || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
const layout = JSON.parse(fs.readFileSync(path.join(here, 'layout.json'), 'utf8'));
const light = fs.readFileSync(path.join(here, '../../site/light.js'), 'utf8');
const silk = /const FRAG = `([\s\S]*?)void main\(\)/.exec(light);
if (!silk) throw new Error('Could not find the shader in site/light.js');
const page = fs.readFileSync(path.join(here, 'background.html'), 'utf8')
  .replace('/*LAYOUT*/null', () => JSON.stringify(layout))
  .replace('/*SILK*/null', () => JSON.stringify(silk[1]));

const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'lipsync-dmg-'));
try {
  const file = path.join(temp, 'background.html');
  fs.writeFileSync(file, page);
  const run = (...args) => execFileSync(chrome, ['--headless', '--hide-scrollbars',
    '--use-angle=swiftshader', '--enable-unsafe-swiftshader', '--force-color-profile=srgb',
    `--user-data-dir=${path.join(temp, 'profile')}`, ...args, `file://${file}`],
  { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'], timeout: 60000 });
  if (!run('--dump-dom').includes('<title>ready</title>')) throw new Error('The background failed to render');
  for (const [scale, name] of [[1, 'background.png'], [2, 'background@2x.png']]) {
    run(`--force-device-scale-factor=${scale}`, `--window-size=${layout.width},${layout.height + layout.bleed}`,
      `--screenshot=${path.join(here, name)}`);
    console.log(`Wrote ${name}`);
  }
} finally {
  fs.rmSync(temp, { recursive: true, force: true });
}
