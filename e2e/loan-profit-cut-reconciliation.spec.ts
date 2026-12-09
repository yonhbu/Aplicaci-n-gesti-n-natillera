import { createClient } from '@supabase/supabase-js';
import { readFileSync } from 'node:fs';
import { expect, test } from './test-fixtures';
import { auditApi, auditRuntime, auditSql } from '../scripts/lib/audit-test-runtime.mjs';

test('Utilidades explica el complemento y confirma una sola obligación con doble clic', async ({ page }) => {
  const runtime = auditRuntime();
  const admin = createClient(runtime.API_URL, runtime.SECRET_KEY, { auth: { persistSession: false, autoRefreshToken: false } });
  const email = 'profit-cut-' + crypto.randomUUID() + '@example.test';
  const user = await admin.auth.admin.createUser({ email, email_confirm: true });
  expect(user.error).toBeNull();
  const userId = user.data.user!.id;
  const setup = readFileSync('supabase/tests/database/loan_profit_cut_reconciliation_test.sql', 'utf8')
    .split('-- BEGIN SYNTHETIC SETUP')[1].split('-- END SYNTHETIC SETUP')[0];
  const cycleId = auditSql([
    'begin; set local request.jwt.claim.sub = ' + "'" + userId + "';",
    setup,
    "select cycle_id from cases where name='reproduction'; commit;"
  ].join('\n')).split(/\s+/).at(-1);
  expect(cycleId).toMatch(/^[0-9a-f-]{36}$/);

  const mailpit = 'http://127.0.0.1:55424';
  await page.goto('/');
  await page.getByLabel('Correo autorizado').fill(email);
  await page.getByRole('button', { name: 'Enviar codigo', exact: true }).click();
  await expect(page.getByLabel('Codigo recibido')).toBeVisible();
  let mailId: string | undefined;
  await expect.poll(async () => {
    const inbox = await (await page.request.get(mailpit + '/api/v1/messages')).json();
    mailId = inbox.messages.find((mail: { ID: string; To?: { Address: string }[] }) => mail.To?.some(to => to.Address === email))?.ID;
    return Boolean(mailId);
  }).toBe(true);
  const message = await (await page.request.get(mailpit + '/api/v1/message/' + encodeURIComponent(mailId!))).json();
  const code = (String(message.Text ?? '') + String(message.HTML ?? '')).match(/\b\d{6}\b/)?.[0];
  expect(code).toBeDefined();
  await page.getByLabel('Codigo recibido').fill(code!);
  await page.getByRole('button', { name: 'Ingresar', exact: true }).click();
  await expect(page.getByRole('heading', { name: 'Inicio', exact: true })).toBeVisible();
  await page.goto('/#/more/profit');
  const [response] = await Promise.all([
    page.waitForResponse(reply => reply.url() === auditApi + '/rest/v1/rpc/preview_loan_profit_periods'),
    page.getByRole('button', { name: /^Calcular al / }).click()
  ]);
  expect(response.ok()).toBe(true);
  const snapshot = await response.json();
  expect(snapshot.cycle_id).toBe(cycleId);
  expect(snapshot.unexplained_amount).toBe(0);
  expect(snapshot.ledger_fund_difference).toBe(0);
  expect(snapshot.withdrawal_complement_total).toBe(1725.15);
  expect(snapshot.confirmation_allowed).toBe(true);
  await expect(page.locator('.value-row').filter({ hasText: 'Utilidad de socios activos de Polla' })).toContainText(/\$\s*1\.242\.850,89/);
  await expect(page.locator('.value-row').filter({ hasText: 'Utilidad congelada original de retirados' })).toContainText(/\$\s*264\.584,55/);
  await expect(page.getByText(/Congelado original \$\s*131\.167,16 · Complemento \$\s*1\.725,15/)).toBeVisible();
  await expect(page.getByText(/^\$\s*132\.892,31$/)).toBeVisible();
  const confirm = page.getByRole('button', { name: 'Confirmar reparto', exact: true });
  await expect(confirm).toBeEnabled();
  const [confirmed] = await Promise.all([
    page.waitForResponse(reply => reply.url() === auditApi + '/rest/v1/rpc/confirm_loan_profit_periods'),
    confirm.dblclick()
  ]);
  expect(confirmed.ok()).toBe(true);
  await expect(page.getByRole('button', { name: 'Pagar a todos los pendientes' })).toBeVisible();
  const ledger = JSON.parse(auditSql(`select json_build_object(
    'distributions', (select count(*) from public.loan_profit_period_distributions where cycle_id='${cycleId}'),
    'complement', count(*) filter (where le.account='utility_distribution_payable' and le.amount=-1725.15),
    'cash', count(*) filter (where le.account='cash'))
    from public.ledger_entries le join public.financial_operations o on o.id=le.operation_id
    where le.cycle_id='${cycleId}' and o.operation_type='loan_profit_period_confirmed';`));
  expect(ledger).toEqual({ distributions: 1, complement: 1, cash: 0 });
});
