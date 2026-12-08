import { createClient } from '@supabase/supabase-js';
import { readFileSync } from 'node:fs';
import { expect, test } from './test-fixtures';
import { auditApi, auditRuntime, auditSql } from '../scripts/lib/audit-test-runtime.mjs';

test('Utilidades muestra el descuadre al centavo y bloquea confirmar el reparto', async ({ page }) => {
  const runtime = auditRuntime();
  const admin = createClient(runtime.API_URL, runtime.SECRET_KEY, { auth: { persistSession: false, autoRefreshToken: false } });
  const client = createClient(runtime.API_URL, runtime.PUBLISHABLE_KEY ?? runtime.ANON_KEY!, { auth: { persistSession: false, autoRefreshToken: false } });
  const email = 'profit-cut-' + crypto.randomUUID() + '@example.test';
  const link = await admin.auth.admin.generateLink({ type: 'magiclink', email });
  expect(link.error).toBeNull();
  const userId = link.data.user!.id;
  const setup = readFileSync('supabase/tests/database/loan_profit_cut_reconciliation_test.sql', 'utf8')
    .split('-- BEGIN SYNTHETIC SETUP')[1].split('-- END SYNTHETIC SETUP')[0];
  const cycleId = auditSql([
    'begin; set local request.jwt.claim.sub = ' + "'" + userId + "';",
    setup,
    "select cycle_id from cases where name='reproduction'; commit;"
  ].join('\n')).split(/\s+/).at(-1);
  const session = await client.auth.verifyOtp({ token_hash: link.data.properties!.hashed_token, type: 'magiclink' });
  expect(session.error).toBeNull();

  await page.goto('/');
  await page.evaluate(async (tokens) => {
    const module = '/src/lib/supabase.ts';
    const { supabase } = await import(/* @vite-ignore */ module);
    const result = await supabase.auth.setSession(tokens);
    if (result.error) throw Error('No se pudo iniciar la sesión sintética.');
  }, { access_token: session.data.session!.access_token, refresh_token: session.data.session!.refresh_token });
  await expect(page.getByRole('heading', { name: 'Inicio', exact: true })).toBeVisible();
  await page.goto('/#/more/profit');
  const [response] = await Promise.all([
    page.waitForResponse(reply => reply.url() === auditApi + '/rest/v1/rpc/preview_loan_profit_periods'),
    page.getByRole('button', { name: /^Calcular al / }).click()
  ]);
  expect(response.ok()).toBe(true);
  const snapshot = await response.json();
  expect(snapshot.cycle_id).toBe(cycleId);
  expect(snapshot.unexplained_amount).toBe(1725.15);
  expect(snapshot.confirmation_allowed).toBe(false);
  await expect(page.getByText(/Reparto bloqueado. Diferencia por conciliar de \$\s*1\.725,15/)).toBeVisible();
  await expect(page.getByRole('button', { name: 'Confirmar reparto', exact: true })).toBeDisabled();
  const records = await client.from('loan_profit_period_distributions').select('id').eq('cycle_id', cycleId!);
  expect(records.error).toBeNull();
  expect(records.data).toEqual([]);
});
