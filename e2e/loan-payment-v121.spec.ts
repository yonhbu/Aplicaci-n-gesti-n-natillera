import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { createClient } from '@supabase/supabase-js';
import { auditApi, auditRuntime, auditSql } from '../scripts/lib/audit-test-runtime.mjs';
import { expect, test } from './test-fixtures';

test('verifies the last installment and recovers a lost receipt response', async ({ page }) => {
  test.setTimeout(150_000);
  const suffix = randomUUID().slice(0, 8);
  const id = (n: string) => suffix + '-0000-4000-8000-000000000' + n;
  const email = 'v121-browser-' + suffix + '@example.test';
  const fixture = readFileSync('supabase/tests/database/loan_payment_v121_test.sql', 'utf8')
    .split('-- Assertions start here.')[0]
    .replaceAll('b1210000', suffix)
    .replace('Synthetic last installment pgTAP', 'Synthetic last installment ' + suffix)
    .replace('synthetic-payment@example.test', 'fixture-' + suffix + '@example.test')
    .replace('synthetic-outsider@example.test', 'outsider-' + suffix + '@example.test')
    .replace('create extension if not exists pgtap with schema extensions;', '')
    .replace('select no_plan();', '');
  auditSql(fixture + '\ncommit;');
  const testDate = auditSql('select public.fin_civil_today();');
  const paymentDate = testDate < '2026-12-15' ? testDate : '2026-12-15';
  const runtime = auditRuntime();
  const admin = createClient(auditApi, runtime.SECRET_KEY, { auth: { persistSession: false, autoRefreshToken: false } });
  const password = randomUUID();
  const { data } = await admin.auth.admin.createUser({ email, password, email_confirm: true });
  if (!data.user) throw Error('No se pudo crear el usuario sintético TEST.');
  auditSql("insert into public.workspace_users(workspace_id,user_id,role) values ('" + id('002') + "','" + data.user.id + "','admin');");

  await page.clock.setFixedTime(new Date(paymentDate + 'T17:00:00Z'));
  await page.route(auditApi + '/rest/v1/rpc/fin_civil_today', route => route.fulfill({ json: paymentDate }));
  await page.goto('/');
  const signedIn = await page.evaluate(async credentials => {
    const { supabase } = await import('/src/lib/supabase.ts');
    const { data, error } = await supabase.auth.signInWithPassword(credentials);
    return !error && !!data.session;
  }, { email, password });
  expect(signedIn).toBe(true);
  await page.goto('/#/loans');
  await page.reload();
  await page.locator('[data-loan-row="' + id('006') + '"]').getByRole('button', { name: 'Ver detalle' }).click();
  await page.getByRole('button', { name: 'Registrar pago', exact: true }).click();
  const sheet = page.getByRole('dialog');
  const submit = sheet.getByRole('button', { name: 'Registrar Pago', exact: true });
  await expect(sheet.getByText(/Última cuota verificada/)).toBeVisible();
  await expect(sheet.getByLabel('Pago', { exact: true })).toHaveValue('160.000');
  await expect(sheet.getByLabel('Capital', { exact: true })).toHaveValue('153.897');
  await expect(sheet.getByLabel('Interés', { exact: true })).toHaveValue('6.103');

  let submitted = 0;
  let reference = '';
  await page.route(auditApi + '/rest/v1/rpc/record_noted_loan_payment', async route => {
    submitted++;
    const payload = route.request().postDataJSON();
    expect(payload).toMatchObject({ p_amount: '160000.00', p_capital_amount: '153897.00', p_interest_amount: '6103.00' });
    reference = payload.p_idempotency_key;
    const response = await route.fetch();
    expect(response.status()).toBe(200);
    await route.abort('connectionreset');
  });
  await submit.evaluate((button: HTMLButtonElement) => { button.click(); button.click(); });
  await expect(sheet.getByText(/El resultado del cobro está pendiente de verificación/)).toBeVisible();
  const lookup = page.waitForResponse(r => r.url().endsWith('/rpc/loan_payment_attempt_status'));
  await sheet.getByRole('button', { name: 'Reintentar cobro original', exact: true }).click();
  const response = await lookup;
  expect(response.request().postDataJSON().p_idempotency_key).toBe(reference);
  expect(await response.json()).toBe('posted');
  await expect(sheet).toHaveCount(0);
  await expect(page.getByText('El cobro ya estaba registrado. Se confirmó el intento original.')).toBeVisible();
  expect(submitted).toBe(1);
  expect(auditSql("select count(*) from public.loan_payments where loan_id='" + id('006') + "' and amount=160000 and interest_amount=6103 and status='posted';")).toBe('1');

  const concurrent = await page.evaluate(async ({ loanId, date }) => {
    const { supabase } = await import('/src/lib/supabase.ts');
    const results = await Promise.all([crypto.randomUUID(), crypto.randomUUID()].map(key =>
      supabase.rpc('record_loan_payment', {
        p_loan_id: loanId, p_payment_date: date, p_idempotency_key: 'ui-' + key,
        p_amount: '160000.00', p_capital_amount: '153899.00', p_interest_amount: '6101.00', p_kind: 'regular'
      })));
    return results.map(result => result.error?.code ?? 'posted');
  }, { loanId: id('007'), date: paymentDate });
  expect(concurrent.sort()).toEqual(['P0001', 'posted']);
  expect(auditSql("select count(*) from public.loan_payments where loan_id='" + id('007') + "' and amount=160000 and capital_amount=153899 and status='posted';")).toBe('1');
});
