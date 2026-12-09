import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { auditContainer, auditSql } from './lib/audit-test-runtime.mjs';

const fixture = readFileSync('supabase/tests/database/loan_profit_cut_reconciliation_test.sql', 'utf8')
  .split('-- BEGIN SYNTHETIC SETUP')[1].split('-- END SYNTHETIC SETUP')[0];
const actor = crypto.randomUUID();
const setup = [
  'begin;',
  "set local request.jwt.claim.sub = '" + actor + "';",
  "insert into auth.users(id,aud,role,email,created_at,updated_at) values(auth.uid(),'authenticated','authenticated','" + actor + "@example.test',now(),now());",
  fixture,
  "select pg_temp.seed('same-key',3); select pg_temp.interest('same-key','fixture-payment','2026-10-22',1000.01);",
  "select pg_temp.seed('competing',3); select pg_temp.interest('competing','fixture-payment','2026-10-22',1000.01);",
  "select pg_temp.seed('unproven',2); select pg_temp.interest('unproven','fixture-payment','2026-09-01',1000); select pg_temp.paid_freeze('unproven',1,449.99,0);",
  `select public.create_b_operation(workspace_id,cycle_id,'concurrent-funded','legacy_opening','2026-12-05','cycles',cycle_id,'{}',
    '[{"account":"cash","amount":2000000,"liquidity_location":"cash"},{"account":"legacy_migration_equity","amount":-2000000}]')
  from cases where name='reproduction';`,
  "select json_object_agg(name,cycle_id) from cases; commit;"
].join('\n');
const ids = JSON.parse(auditSql(setup).split(/\r?\n/).at(-1));

function query(sql, end = 'rollback') {
  return "begin; set local natillera.civil_today='2026-12-05'; set local request.jwt.claim.sub='" + actor +
    "'; set local role authenticated; " + sql + '; ' + end + ';';
}

function run(sql) {
  return new Promise((resolve, reject) => {
    const child = spawn('docker', [
      'exec', '-i', auditContainer, 'psql', '-U', 'postgres', '-d', 'postgres', '-X', '-Atq', '-v', 'ON_ERROR_STOP=1'
    ], { stdio: ['pipe', 'pipe', 'pipe'], windowsHide: true });
    let output = '', errors = '';
    child.stdout.on('data', data => { output += data; });
    child.stderr.on('data', data => { errors += data; });
    child.on('error', reject);
    child.on('close', exit => exit === 0 ? resolve(output.trim()) : reject(new Error(errors)));
    child.stdin.end(sql);
  });
}

function confirmation(cycle, key, hash) {
  return query("select (public.confirm_loan_profit_periods('" + cycle + "','2026-12-05','" + key + "','" + hash + "')).id", 'commit');
}

const hashFor = cycle => auditSql(query("select public.preview_loan_profit_periods('" + cycle + "','2026-12-05')->>'preview_hash'"));
const both = async (cycle, firstKey, secondKey) => {
  const hash = hashFor(cycle);
  // Touch the cycle first and briefly keep the real transaction lock open, so the other call must serialize.
  const first = confirmation(cycle, firstKey, hash).replace('; commit;', '; select pg_sleep(0.15); commit;');
  return Promise.allSettled([run(first), run(confirmation(cycle, secondKey, hash))]);
};

const same = await both(ids['same-key'], 'concurrent-same-key', 'concurrent-same-key');
assert(same.every(result => result.status === 'fulfilled'));
assert.match(same[0].value, /^[0-9a-f-]{36}$/);
assert.equal(same[0].value, same[1].value);

const contenders = await both(ids.competing, 'concurrent-first', 'concurrent-second');
assert.equal(contenders.filter(result => result.status === 'fulfilled').length, 1);
assert.match(contenders.find(result => result.status === 'rejected').reason.message, /datos cambiaron desde el calculo/);

const blocked = await both(ids.unproven, 'concurrent-blocked-first', 'concurrent-blocked-second');
assert(blocked.every(result => result.status === 'rejected' && /fondo de utilidades no concilia/.test(result.reason.message)));

const approved = await both(ids.reproduction, 'concurrent-complement-key', 'concurrent-complement-key');
assert(approved.every(result => result.status === 'fulfilled'));
assert.equal(approved[0].value, approved[1].value);

const metrics = JSON.parse(auditSql(
  "select json_build_object('published',count(*),'allocated',sum(d.collective_total),'ledger_obligations'," +
  "(select -sum(amount) from public.ledger_entries where account='utility_distribution_payable' and cycle_id in ('" +
  ids['same-key'] + "','" + ids.competing + "','" + ids.reproduction + "'))) " +
  "from public.loan_profit_period_distributions d where d.cycle_id in ('" +
  ids['same-key'] + "','" + ids.competing + "','" + ids.reproduction + "');"
));
assert.deepEqual(metrics, { published: 3, allocated: 1510960.61, ledger_obligations: 1510960.61 });
assert.equal(auditSql(`select count(*) from public.ledger_entries where cycle_id='${ids.reproduction}'
  and account='utility_distribution_payable' and amount=-1725.15;`), '1');

const distribution = approved[0].value;
const allocation = auditSql(`select id from public.loan_profit_period_allocations where distribution_id='${distribution}' and amount=132892.31;`);
const [individual, bulk] = await Promise.all([
  run(query(`select (public.pay_loan_profit_allocation('${allocation}','concurrent-individual','2026-12-05','cash',null,'Fixture')).id`, 'commit')),
  run(query(`select (public.pay_loan_profit_periods('${distribution}','concurrent-bulk','2026-12-05','cash',null,'Fixture')).id`, 'commit'))
]);
assert.equal(individual, allocation);
assert.equal(bulk, distribution);
assert.equal(auditSql(`select count(*) from public.financial_operations where cycle_id='${ids.reproduction}'
  and operation_type='loan_profit_period_paid' and reference_id='${allocation}';`), '1');
console.log('PASS: confirmaciones concurrentes, complemento único, descuadre bloqueado y pago individual concurrente con pago por lote.');
