import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { createClient } from '@supabase/supabase-js';
import { auditApi, auditRuntime, auditSql } from '../scripts/lib/audit-test-runtime.mjs';
import { expect, test } from './test-fixtures';

test('shows the current loan closure, disburses from bank, and recovers a committed prize reversal', async ({ page }) => {
  test.setTimeout(180_000);
  const token = randomUUID().slice(0, 8);
  const id = (suffix: string) => token + '-0000-4000-8000-000000000' + suffix;
  const cycle = "'" + id('003') + "'";
  const fixture = readFileSync('supabase/tests/database/forensic_v122_test.sql', 'utf8')
    .split('-- Assertions start here.')[0]
    .replaceAll('a1220000', token)
    .replace('v122-prize@example.test', 'v122-fixture-' + token + '@example.test')
    .replace('Synthetic post-cut prize', 'Synthetic post-cut prize ' + token)
    .replace('create extension if not exists pgtap with schema extensions;', '')
    .replace('select no_plan();', '');
  auditSql(fixture + [
    "select public.record_bank_external_financing(" + cycle + ",(select id from public.bank_accounts where display_name='Synthetic V12.2 bank'),'synthetic-v122-bank-extra','2026-11-01',100000,'Synthetic bank funding');",
    "select public.record_internal_liquidity_transfer(" + cycle + ",'synthetic-v122-cash','2026-11-01','bank',(select id from public.bank_accounts where display_name='Synthetic V12.2 bank'),'cash',null,380000,'Synthetic funding');",
    "select public.confirm_loan_disbursement((public.create_loan_contract(" + cycle + ",'synthetic-v122-loan',null,'External synthetic borrower',null,380000,'amortized','MONTHLY_FIXED',0,1,'2026-11-01')).id,'synthetic-v122-disburse','2026-11-01');",
    "select public.record_loan_payment((select id from public.loan_contracts where idempotency_key='synthetic-v122-loan'),'synthetic-v122-closing-payment','2026-12-07',380000,380000,0,'regular');",
    "select public.confirm_located_loan_disbursement((public.create_loan_contract(" + cycle + ",'synthetic-v122-open-loan',null,'Synthetic overdue borrower',null,1000,'fixed_interest','MONTHLY_FIXED',0.05,1,'2026-11-01')).id,'synthetic-v122-open-disburse','2026-11-01','bank',(select id from public.bank_accounts where display_name='Synthetic V12.2 bank'));",
    "select public.create_loan_contract(" + cycle + ",'synthetic-v122-bank-loan',null,'Synthetic bank borrower',null,10000,'fixed_interest','MONTHLY_FIXED',0.05,1,'2026-11-01');",
    'commit;'
  ].join('\n'));

  const runtime = auditRuntime();
  const client = createClient(auditApi, runtime.SECRET_KEY, { auth: { persistSession: false, autoRefreshToken: false } });
  const email = 'v122-browser-' + token + '@example.test';
  const password = randomUUID();
  const { data } = await client.auth.admin.createUser({ email, password, email_confirm: true });
  if (!data.user) throw new Error('No se pudo preparar la identidad sintética.');
  auditSql("insert into public.workspace_users(workspace_id,user_id,role) values ('" + id('002') + "','" + data.user.id + "','admin');");
  const loan = auditSql("select id from public.loan_contracts where cycle_id=" + cycle + " and idempotency_key='synthetic-v122-loan';");
  const bankLoan = auditSql("select id from public.loan_contracts where cycle_id=" + cycle + " and idempotency_key='synthetic-v122-bank-loan';");
  const prize = auditSql("select id from public.polla_prizes where cycle_id=" + cycle + " and idempotency_key='synth-v122-prize-after-7';");
  const competingPrize = auditSql("select id from public.polla_prizes where cycle_id=" + cycle + " and idempotency_key='synth-v122-prize-after-9';");
  await page.clock.setFixedTime(new Date('2026-12-07T17:00:00Z'));
  await page.route(auditApi + '/rest/v1/rpc/fin_civil_today', route => route.fulfill({ json: '2026-12-07' }));
  await page.goto('/#/loans');
  const signedIn = await page.evaluate(async credentials => {
    const { supabase } = await import('/src/lib/supabase.ts');
    const { data, error } = await supabase.auth.signInWithPassword(credentials);
    return !error && !!data.session;
  }, { email, password });
  expect(signedIn).toBe(true);
  await page.reload();
  await page.goto('/#/home');
  const agenda = page.getByRole('article').filter({ has: page.getByRole('heading', { name: 'Próximos cobros', exact: true }) });
  const reportCut = page.getByLabel('Fecha de corte', { exact: true });
  await expect(reportCut).toHaveValue('2026-12-05');
  for (const reportDate of ['2026-12-05', '2026-11-30']) {
    await reportCut.fill(reportDate);
    await expect(agenda.getByRole('button', { name: /Synthetic overdue borrower, Vencido/ })).toBeVisible();
    await expect(agenda.getByRole('button', { name: /External synthetic borrower/ })).toHaveCount(0);
  }
  await reportCut.fill('2026-12-05');
  await page.goto('/#/loans');
  await expect(page.getByRole('heading', { name: 'Préstamos', exact: true })).toBeVisible();
  const row = page.locator('[data-loan-row="' + loan + '"]');
  await expect(row).toHaveCount(0);
  await page.getByRole('button', { name: /^Pagados/ }).click();
  await row.getByRole('button', { name: 'Ver detalle' }).click();
  const detail = page.locator('[data-loan-detail="' + loan + '"]');
  await expect(detail.getByRole('button', { name: 'Registrar pago', exact: true })).toHaveCount(0);
  await expect(detail.locator('[data-loan-payment-row]')).toHaveCount(1);

  await page.getByRole('button', { name: /^Abiertos/ }).click();
  const draft = page.locator('[data-loan-row="' + bankLoan + '"]');
  await draft.getByRole('button', { name: 'Desembolsar' }).click();
  const disbursement = page.getByRole('dialog', { name: 'Desembolsar préstamo' });
  await disbursement.getByLabel('Fecha del desembolso').fill('2026-11-01');
  await disbursement.getByRole('group', { name: 'Origen del desembolso' }).getByRole('button', { name: 'Banco' }).click();
  const postedFromBank = page.waitForResponse(r => r.url().endsWith('/rpc/confirm_located_loan_disbursement'));
  await disbursement.getByRole('button', { name: 'Confirmar desembolso' }).click();
  expect((await postedFromBank).status()).toBe(200);
  await expect(disbursement).toHaveCount(0);
  expect(auditSql("select count(*) from public.ledger_entries where loan_id='" + bankLoan + "' and account='cash' and liquidity_location='bank' and bank_account_id is not null and amount=-10000;")).toBe('1');

  await page.goto('/#/polla');
  await page.getByRole('button', { name: 'Julio', exact: true }).click();
  const award = page.locator('[data-prize-row="' + prize + '"]');
  await award.getByRole('button', { name: 'Anular premio' }).click();
  const dialog = page.getByRole('dialog');
  let calls = 0;
  let originalKey = '';
  await page.route(auditApi + '/rest/v1/rpc/reverse_polla_prize', async route => {
    calls++;
    originalKey = route.request().postDataJSON().p_idempotency_key;
    const committed = await route.fetch();
    expect(committed.status()).toBe(200);
    await route.abort('connectionreset');
  }, { times: 1 });
  await dialog.getByRole('button', { name: 'Confirmar anulación' }).evaluate((button: HTMLButtonElement) => {
    button.click();
    button.click();
  });
  await expect(dialog.getByText(/Resultado de la anulación pendiente de verificar/)).toBeVisible();
  const lookupResponse = page.waitForResponse(r => r.url().endsWith('/rpc/polla_prize_reversal_status'));
  await dialog.getByRole('button', { name: 'Verificar anulación' }).click();
  const lookup = await lookupResponse;
  expect(lookup.request().postDataJSON().p_idempotency_key).toBe(originalKey);
  expect(await lookup.json()).toBe('posted');
  await expect(dialog).toHaveCount(0);
  expect(calls).toBe(1);
  expect(auditSql("select count(*) from public.financial_operations where cycle_id=" + cycle + " and idempotency_key='" + originalKey + "';")).toBe('1');

  const race = await page.evaluate(async prizeId => {
    const { supabase } = await import('/src/lib/supabase.ts');
    const results = await Promise.all(['race-first', 'race-second'].map(key => supabase.rpc('reverse_polla_prize', {
      p_prize_id: prizeId, p_idempotency_key: key, p_effective_date: '2026-12-07', p_reason: 'Synthetic concurrency'
    })));
    return results.map(result => result.error?.code ?? 'posted');
  }, competingPrize);
  expect(race.sort()).toEqual(['P0001', 'posted']);
  expect(auditSql("select count(*) from public.financial_operations where cycle_id=" + cycle + " and operation_type='polla_prize_cancelled';")).toBe('2');
});
