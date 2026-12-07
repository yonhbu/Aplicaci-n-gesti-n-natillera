import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { createClient } from '@supabase/supabase-js';
import { auditApi, auditRuntime, auditSql } from '../scripts/lib/audit-test-runtime.mjs';
import { expect, test } from './test-fixtures';

test('future fixed-interest account displays the server prepayment quote and remains a simulation', async ({ page }, info) => {
  const suffix = randomUUID().slice(0, 8);
  const id = (n: string) => `${suffix}-0000-4000-8000-000000000${n}`;
  const email = `v12-browser-${suffix}@example.test`;
  const fixture = readFileSync('supabase/tests/database/settlement_interest_v12_test.sql', 'utf8')
    .split('-- Tests start here.')[0]
    .replaceAll('a1200000', suffix)
    .replaceAll('V12 synthetic', `V12 browser ${suffix}`)
    .replace('v12-exit@example.test', `v12-fixture-${suffix}@example.test`)
    .replace('create extension if not exists pgtap;', '')
    .replace('select no_plan();', '');
  auditSql(fixture + '\ncommit;');
  const runtime = auditRuntime();
  const admin = createClient(auditApi, runtime.SECRET_KEY, { auth: { persistSession: false, autoRefreshToken: false } });
  const { data, error } = await admin.auth.admin.createUser({ email, password: randomUUID(), email_confirm: true });
  if (error || !data.user) throw Error('No se pudo crear el usuario sintético TEST.');
  auditSql(`insert into public.workspace_users(workspace_id,user_id,role) values ('${id('002')}','${data.user.id}','admin');`);
  const loan = auditSql(`select id from public.loan_contracts where cycle_id = '${id('003')}';`);

  await page.clock.setFixedTime(new Date('2026-12-03T17:00:00Z'));
  await page.route(`${auditApi}/rest/v1/rpc/fin_civil_today`, route => route.fulfill({ json: '2026-12-03' }));
  await page.goto('/');
  await page.getByLabel('Correo autorizado').fill(email);
  await page.getByRole('button', { name: 'Enviar codigo', exact: true }).click();
  await page.getByLabel('Codigo recibido').waitFor();
  const mailbox = 'http://127.0.0.1:55424/api/v1';
  const { messages } = await (await page.request.get(mailbox + '/messages')).json();
  const mail = messages.find((message: { To?: { Address: string }[] }) => message.To?.some(to => to.Address === email));
  expect(mail).toBeTruthy();
  const body = await (await page.request.get(mailbox + '/message/' + mail.ID)).json();
  const code = (String(body.Text ?? '') + String(body.HTML ?? '')).match(/\b\d{6}\b/)?.[0];
  expect(code).toBeTruthy();
  await page.getByLabel('Codigo recibido').fill(code!);
  await page.getByRole('button', { name: 'Ingresar', exact: true }).click();
  await expect(page.getByRole('heading', { name: 'Inicio', exact: true })).toBeVisible();

  const prepay = await page.evaluate(async loanId => {
    const { supabase } = await import('/src/lib/supabase.ts');
    const result = await supabase.rpc('quote_loan_prepayment', { p_loan_id: loanId, p_quote_date: '2026-12-05' });
    if (result.error) throw Error(result.error.message);
    return result.data;
  }, loan);
  await page.goto('/#/more/settlements');
  await page.locator(`[data-settlement-member="${id('005')}"]`).click();
  const sheet = page.getByRole('dialog');
  await sheet.getByLabel('Fecha de corte', { exact: true }).fill('2026-12-05');
  const response = page.waitForResponse(r => r.url() === auditApi + '/rest/v1/rpc/preview_member_settlement');
  await sheet.getByRole('button', { name: 'Calcular', exact: true }).click();
  const preview = await (await response).json();
  expect(preview.debt_items[0].quote).toEqual(prepay);
  expect(preview.net).toBe(793188.73);
  await expect(sheet.getByText('Interés exigible al cancelar')).toBeVisible();
  await expect(sheet.getByText('$ 15.000,00', { exact: true })).toBeVisible();
  await expect(sheet.getByText('Interés ya satisfecho')).toBeVisible();
  await sheet.getByText('Política y evidencia').click();
  await expect(sheet.getByText('Primer interés contractual pendiente')).toBeVisible();
  await expect(sheet.getByRole('button', { name: 'Confirmar cuenta final' })).toBeDisabled();
  await expect(sheet.getByText(/Simulación de una fecha futura/)).toBeVisible();
  await expect(sheet.getByText('Primero confirme el reparto de rendimientos Pibank del cierre.')).toBeVisible();
  await page.screenshot({ path: info.outputPath('simulacion-cuenta-final.png'), fullPage: true, animations: 'disabled' });
  expect(auditSql(`select count(*) from public.member_settlements where cycle_id = '${id('003')}';`)).toBe('0');
});
