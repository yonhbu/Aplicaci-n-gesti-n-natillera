import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';
import { resolve, sep } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';

const schemaRequired = '20261208170240';
const { version: appVersion } = JSON.parse(readFileSync(new URL('../app-version.json', import.meta.url), 'utf8'));
const site = 'https://animated-khapse-b89d4a.netlify.app';
const backend = 'https://cuqkyiydquullblevmhs.supabase.co';
const action = process.argv[2];
const commit = action === 'verify' ? process.env.GITHUB_SHA : process.env.COMMIT_REF;
if (action !== 'guard-preview' && !/^[0-9a-f]{40}$/.test(commit ?? '')) throw Error('El commit de publicación debe ser un SHA completo.');

const digest = value => createHash('sha256').update(value).digest('hex');
const htmlAsset = html => html.match(/<script\b[^>]*\bsrc="(\/assets\/[^"]+\.js)"[^>]*>/)?.[1];
const publicationUrl = path => new URL(path, site);
const options = { cache: 'no-store', redirect: 'error' };

async function runUntilReady(label, check) {
  const deadline = Date.now() + 8 * 60_000;
  do {
    try {
      const result = await check();
      if (result) return result;
    } catch (error) {
      if (!(error instanceof TypeError) && !['TimeoutError', 'AbortError', 'SyntaxError'].includes(error.name)) throw error;
    }
    if (Date.now() < deadline) await delay(10_000);
  } while (Date.now() < deadline);
  throw Error(`La verificación de ${label} agotó el tiempo. Se requiere revisar el despliegue.`);
}

if (action === 'guard-preview') {
  if (process.env.VITE_SUPABASE_URL?.trim().replace(/\/$/, '') === backend) {
    throw Error('El despliegue de prueba requiere un Supabase ajeno a producción.');
  }
} else if (action === 'wait-for-schema' || action === 'record') {
  const appUrl = process.env.VITE_SUPABASE_URL?.replace(/\/$/, '');
  const key = process.env.VITE_SUPABASE_PUBLISHABLE_KEY;
  if (process.env.CONTEXT !== 'production' || appUrl !== backend || !key) {
    throw Error('El entorno Netlify debe ser producción, con el Supabase de Natillera y su clave pública.');
  }
  const schema = await runUntilReady('la migración productiva', async () => {
    const response = await fetch(backend + '/rest/v1/rpc/natillera_release_schema', {
      ...options, method: 'POST', headers: { apikey: key, 'content-type': 'application/json' },
      body: '{}', signal: AbortSignal.timeout(8_000),
    });
    if (response.status === 401 || response.status === 403) throw Error('Supabase rechazó la credencial pública de Netlify.');
    if (!response.ok) return null;
    const version = await response.json();
    return typeof version === 'string' && /^\d{14}$/.test(version) && version >= schemaRequired ? version : null;
  });
  if (action === 'record') {
    const asset = htmlAsset(readFileSync('dist/index.html', 'utf8'));
    if (!asset) throw Error('El HTML compilado debe referir un bundle local.');
    const dist = resolve('dist');
    const file = resolve(dist, '.' + asset);
    if (!file.startsWith(dist + sep)) throw Error('El bundle queda fuera del directorio de publicación.');
    const bytes = readFileSync(file);
    if (!bytes.includes(backend) || !bytes.includes(appVersion)) {
      throw Error('El bundle no contiene el proyecto Supabase y la versión esperados.');
    }
    writeFileSync('dist/release.json', JSON.stringify({ version: appVersion, commit, schema, asset, sha256: digest(bytes) }) + '\n');
  }
  console.log(`Supabase compatible con ${schemaRequired}. Esquema ${schema} y commit ${commit}.`);
} else if (action === 'verify') {
  const release = await runUntilReady('la publicación Netlify', async () => {
    const response = await fetch(publicationUrl('/release.json'), { ...options, signal: AbortSignal.timeout(8_000) });
    if (!response.ok) return null;
    const value = await response.json();
    if (value?.commit !== commit) return null;
    if (value.version !== appVersion) throw Error('La versión publicada no coincide con la versión de la app.');
    if (typeof value.schema !== 'string' || !/^\d{14}$/.test(value.schema) || value.schema < schemaRequired) {
      throw Error('La publicación declara un esquema incompatible.');
    }
    return value;
  });
  const html = await fetch(publicationUrl('/'), { ...options, signal: AbortSignal.timeout(8_000) });
  if (!html.ok || !release.asset || htmlAsset(await html.text()) !== release.asset) {
    throw Error('El HTML público difiere del manifiesto del commit.');
  }
  const response = await fetch(publicationUrl(release.asset), { ...options, signal: AbortSignal.timeout(8_000) });
  const bundle = Buffer.from(await response.arrayBuffer());
  if (!response.ok || digest(bundle) !== release.sha256 || !bundle.includes(backend) || !bundle.includes(appVersion)) {
    throw Error('El paquete público difiere del manifiesto, del proyecto Supabase o de la versión esperada.');
  }
  console.log(`Versión ${appVersion} verificada en ${site}. Commit ${commit} y esquema ${release.schema}.`);
} else {
  throw Error('Use wait-for-schema, record o verify.');
}
