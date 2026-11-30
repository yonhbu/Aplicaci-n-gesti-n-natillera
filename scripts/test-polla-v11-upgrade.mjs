import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { auditRuntime, auditSql } from './lib/audit-test-runtime.mjs';

auditRuntime();
const version = () => auditSql('select max(version) from supabase_migrations.schema_migrations;');
assert.equal(version(), '20261127000100', 'El ensayo de actualización requiere TEST con esquema V10.');

const fixture = readFileSync('supabase/tests/database/polla_v11_test.sql', 'utf8').replace(/\r\n/g, '\n');
const setupEnd = fixture.indexOf('set local role authenticated;\ncreate temporary view v11_budget');
assert.ok(setupEnd > 0, 'No se encontró el inicio de las comprobaciones de V11.');
const prefix = randomBytes(4).toString('hex');
const id = suffix => `${prefix}-0000-4000-8000-000000000${suffix}`;
const auth = `select set_config('request.jwt.claim.sub','${id('001')}',true);`;
auditSql(fixture.slice(0, setupEnd)
  .replace(/create extension if not exists pgtap;\s*select plan\(\d+\);/, '')
  .replaceAll('v11-sql-', `v11-upgrade-${prefix}-`)
  .replace('Polla V11 SQL TEST', `Polla V11 upgrade ${prefix}`)
  .replaceAll('a1100000', prefix) + '\ncommit;');

const entities = ['polla_activities', 'polla_participants', 'polla_contributions', 'polla_historical_rights',
  'polla_prizes', 'member_capital_credits', 'savings_contributions', 'financial_operations', 'ledger_entries'];
const snapshot = () => JSON.parse(auditSql(`select jsonb_build_object(${entities.map(t => `
  '${t}',(select coalesce(jsonb_agg(to_jsonb(r)-'game_id'-'receipt_operation_id' order by id),'[]')
    from public.${t} r where workspace_id='${id('003')}')`).join(',')});`));
const before = snapshot();
assert.equal(before.polla_prizes.length, 5);
assert.equal(before.polla_historical_rights.length, 10);

execFileSync(process.execPath, ['node_modules/supabase/dist/supabase.js', 'migration', 'up', '--local', '--workdir', '.supabase-test'],
  { stdio: ['ignore', 'pipe', 'pipe'], windowsHide: true });
assert.equal(version(), '20261130000200');
assert.deepEqual(snapshot(), before, 'La actualización debe conservar filas completas, importes y derechos de V10.');

const reconciliation = JSON.parse(auditSql(`begin;${auth}set local role authenticated;
select public.polla_monthly_reconciliation('${id('004')}');rollback;`).split('\n').at(-1));
assert.equal(Number(reconciliation.global_pool), 630000);
assert.equal(reconciliation.months.length, 3);
assert.equal(Number(reconciliation.months.find(row => row.period_month === 6).available), 50000);

auditSql(`begin;${auth}set local natillera.civil_today='2027-03-01';set local role authenticated;
select public.register_monthly_member_receipt('${id('301')}',2,'2027-01-15',160000,'automatic','cash',null,150000,10000,'upgrade-test-receipt');commit;`);
const result = JSON.parse(auditSql(`begin;
  ${auth}
  set local natillera.restore_test='on';
  set local lock_timeout='20s';
  create temporary table v11_backup as select public.export_natillera_backup('${id('003')}') as data;
  -- The verified TEST fixture is restored into the empty domain in this transaction. ROLLBACK preserves TEST fixtures.
  do $$ begin
    execute 'truncate ' || (select string_agg(format('public.%I',t), ',') from unnest(public.natillera_backup_tables()) t);
  end $$;
  select public.restore_natillera_workspace(data) from v11_backup;
  rollback;`).split('\n').at(-1));
assert.equal(result.result, 'restored_and_compared');
assert.equal(result.entity_differences, 0);
assert.equal(result.unbalanced_operations, 0);
assert.equal(Object.keys(result.counts).length, 46);
assert.equal(result.counts.polla_games, 5);
assert.equal(result.counts.polla_historical_rights, 10);
assert.equal(result.counts.savings_contributions, 1);

mkdirSync('incoming/polla-v11', { recursive: true });
writeFileSync('incoming/polla-v11/upgrade-restore.json', JSON.stringify({
  comparedV10Entities: entities, ledgerUnchanged: true, reconciliation,
  restore: { collections: Object.keys(result.counts).length, entityDifferences: 0, unbalancedOperations: 0 }
}, null, 2));
console.log('PASS: actualización V10 → V11 y restauración completa de 46 colecciones sintéticas en TEST.');
