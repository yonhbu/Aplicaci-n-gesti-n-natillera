import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { auditRuntime, auditSql } from './lib/audit-test-runtime.mjs';

auditRuntime();
const schemaVersion = () => auditSql('select max(version) from supabase_migrations.schema_migrations;');
assert.equal(schemaVersion(), '20261130000200', 'El ensayo requiere un TEST descartable reconstruido hasta V11.');
const prefix = randomUUID().slice(0, 8);
const id = n => `${prefix}-0000-4000-8000-000000000${n}`;
const setup = readFileSync('supabase/tests/database/settlement_interest_v12_test.sql', 'utf8')
  .split('-- Tests start here.')[0]
  .replace('create extension if not exists pgtap;', '')
  .replace('select no_plan();', '')
  .replaceAll('a1200000', prefix)
  .replaceAll('V12 synthetic', `V12 upgrade ${prefix}`)
  .replace('v12-exit@example.test', `v12-upgrade-${prefix}@example.test`);
auditSql(setup + `
  select public.record_bank_external_financing('${id('003')}',
    (select id from public.bank_accounts where workspace_id = '${id('002')}'),
    'v12-upgrade-financing', '2026-12-01', 1000000, 'Financiación sintética para prueba');
  select public.confirm_member_settlement('${id('005')}', 'v12-upgrade-old-final', '2026-12-04', 0, 0, 0,
    public.preview_member_settlement('${id('005')}', '2026-12-04', 0, 0, 0)->>'preview_hash');
  select public.pay_member_settlement((select id from public.member_settlements where cycle_id = '${id('003')}'),
    'v12-upgrade-old-payout', '2026-12-05', 'bank',
    (select id from public.bank_accounts where workspace_id = '${id('002')}'), 'Pago histórico sintético');
  commit;`);

const entities = [
  'loan_contracts', 'loan_schedules', 'loan_payments', 'loan_payment_applications', 'member_settlements',
  'member_settlement_debt_applications', 'member_settlement_payments', 'financial_operations', 'ledger_entries', 'audit_events'
];
const fingerprint = () => JSON.parse(auditSql(`select jsonb_build_object(${entities.map(table => `
  '${table}', (select jsonb_build_object('count', count(*),
    'hash', md5(coalesce(jsonb_agg(to_jsonb(r) order by id)::text, '[]')))
    from public.${table} r where workspace_id = '${id('002')}')`).join(',')});`));
const before = fingerprint();
assert.equal(before.member_settlements.count, 1);
assert.equal(before.member_settlement_payments.count, 1);
assert.equal(auditSql(`select net_amount from public.member_settlements where cycle_id = '${id('003')}';`), '758188.73');

execFileSync(process.execPath, ['node_modules/supabase/dist/supabase.js', 'migration', 'up', '--local', '--workdir', '.supabase-test'],
  { stdio: ['ignore', 'pipe', 'pipe'], windowsHide: true });
assert.equal(schemaVersion(), '20261203000100');
assert.deepEqual(fingerprint(), before, 'V12 debe preservar exactamente las filas financieras e históricas.');
const oldId = auditSql(`select id from public.member_settlements where cycle_id = '${id('003')}';`);
const retry = auditSql(`begin;
  set local request.jwt.claim.sub = '${id('001')}';
  select (public.confirm_member_settlement('${id('005')}', 'v12-upgrade-old-final', '2026-12-04', 0, 0, 0,
    (select preview_hash from public.member_settlements where id = '${oldId}'))).id;
  rollback;`);
assert.equal(retry, oldId);
mkdirSync('incoming/settlement-interest-v12', { recursive: true });
writeFileSync('incoming/settlement-interest-v12/upgrade.json',
  JSON.stringify({ status: 'PASS', before: 'V11', after: 'V12', preserved: entities, historicalRetry: true }, null, 2));
console.log('PASS: la actualización V11 → V12 preserva la cuenta pagada, la cartera, el ledger y el reintento histórico.');
