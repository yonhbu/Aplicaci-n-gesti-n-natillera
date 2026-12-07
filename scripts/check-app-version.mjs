import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';

const base = process.env.RELEASE_BASE_SHA ?? process.argv[2];
if (!/^[a-f0-9]{40}$/.test(base ?? '')) throw Error('Indica el SHA base completo de la publicación.');

const git = (...args) => execFileSync('git', args, { encoding: 'utf8' });
const releasePaths = [
  'app-version.json', 'src', 'public', 'index.html', 'vite.config.ts',
  'package.json', 'package-lock.json', 'netlify.toml', 'scripts/netlify-release.mjs',
  'supabase/migrations', 'supabase/functions',
];
const changed = git('diff', '--name-only', base, 'HEAD', '--', ...releasePaths).trim();
if (changed) {
  const current = JSON.parse(readFileSync(new URL('../app-version.json', import.meta.url), 'utf8')).version;
  const previousLabel = git('ls-tree', '--name-only', base, 'app-version.json').trim()
    ? JSON.parse(git('show', base + ':app-version.json')).version
    : git('show', base + ':src/ui/App.tsx').match(/Versión (\d+\.\d+(?:\.\d+)?)/)?.[1];
  const previous = /^\d+\.\d+$/.test(previousLabel ?? '') ? previousLabel + '.0' : previousLabel;
  const versionPattern = /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/;
  if (!versionPattern.test(current ?? '') || !versionPattern.test(previous ?? '')) {
    throw Error('La versión de la app debe usar la forma mayor.menor.parche.');
  }
  const previousParts = previous.split('.').map(BigInt);
  const currentParts = current.split('.').map(BigInt);
  const changedPart = currentParts.findIndex((part, index) => part !== previousParts[index]);
  if (changedPart < 0 || currentParts[changedPart] < previousParts[changedPart]) {
    throw Error('Los cambios de la app requieren una versión mayor que ' + previous + ' en app-version.json.');
  }
  console.log('Versión de la app: ' + previous + ' → ' + current + '.');
}
