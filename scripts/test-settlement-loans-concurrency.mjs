import {execFileSync,spawn} from 'node:child_process';
import {readFileSync,writeFileSync,mkdirSync} from 'node:fs';
const container='supabase_db_natillera-manager-test';
const ports=JSON.parse(execFileSync('docker',['inspect','--format','{{json .HostConfig.PortBindings}}',container],{encoding:'utf8',stdio:['ignore','pipe','pipe'],windowsHide:true}));
if(!ports['5432/tcp']?.some(p=>p.HostPort==='55422'))throw Error('Solo TEST55422.');
const args=['exec','-i',container,'psql','-U','postgres','-d','postgres','-X','-Atq','-v','ON_ERROR_STOP=1'];
const sql=text=>execFileSync('docker',args,{input:text,encoding:'utf8',stdio:['pipe','pipe','pipe'],windowsHide:true,maxBuffer:3e6}).trim();
const prefix=crypto.randomUUID().slice(0,8),id=n=>prefix+'-0000-4000-8000-'+String(n).padStart(12,'0');
const setup=readFileSync('supabase/tests/database/settlement_loan_consistency_test.sql','utf8').split('grant select on p005,p013')[0].replace('create extension if not exists pgtap;','').replace('select no_plan();','').replaceAll('a5000000',prefix).replaceAll('fin-recon-edna@example.test','concurrent-'+prefix+'@example.test').replaceAll('Synthetic completion','Concurrent settlement '+prefix);
sql(setup+'commit;');
const pre=`begin;set local natillera.civil_today='2026-10-20';set local request.jwt.claim.sub='${id(1)}';set local role authenticated;`;
const quote=()=>sql(pre+`select public.preview_member_settlement('${id(5)}','2026-10-20',0,0,0)->>'preview_hash';rollback;`);
const bank=sql(`select id from public.bank_accounts where workspace_id='${id(2)}';`);
sql(pre+`select public.record_settlement_completion('${id(5)}','concurrent-completion','2026-10-20',19368.49,'${bank}','Synthetic received before concurrent confirmation','2026-10-20',0,0,0,'${quote()}');commit;`);
const hash=quote();
const concurrent=text=>new Promise((resolve,reject)=>{const p=spawn('docker',args,{stdio:['pipe','pipe','pipe'],windowsHide:true});let out='',error='';p.stdout.on('data',v=>out+=v);p.stderr.on('data',v=>error+=v);p.on('error',reject);p.on('close',code=>code===0?resolve(out.trim()):reject(Error(error)));p.stdin.end(text);});
const confirm=pre+`select(public.confirm_member_settlement('${id(5)}','concurrent-final','2026-10-20',0,0,0,'${hash}')).id;commit;`;
const confirmed=await Promise.all([concurrent(confirm),concurrent(confirm)]);
if(confirmed[0]!==confirmed[1])throw Error('Confirmacion concurrente duplicada.');
const settlement=confirmed[0];
if(!/^[0-9a-f-]{36}$/.test(settlement))throw Error('Respuesta de confirmacion invalida.');
const payout=pre+`select(public.pay_member_settlement('${settlement}','concurrent-payout','2026-10-20','bank','${bank}','Synthetic single payout')).id;commit;`;
const paid=await Promise.all([concurrent(payout),concurrent(payout)]);
if(paid[0]!==paid[1])throw Error('Pago concurrente duplicado.');
const result=JSON.parse(sql(`select jsonb_build_object('settlements',(select count(*)from public.member_settlements where cycle_id='${id(3)}'),'applications',(select count(*)from public.member_settlement_debt_applications where cycle_id='${id(3)}'),'paidContracts',(select count(*)from public.loan_contracts where cycle_id='${id(3)}'and status='paid'),'payments',(select count(*)from public.member_settlement_payments where cycle_id='${id(3)}'),'loanReceipts',(select count(*)from public.loan_payments where cycle_id='${id(3)}'),'bank',(select sum(amount)from public.ledger_entries where cycle_id='${id(3)}'and account='cash'and bank_account_id='${bank}'),'principal',(select sum(amount)from public.ledger_entries where cycle_id='${id(3)}'and account='loans_receivable'),'unbalanced',(select count(*)from(select operation_id from public.ledger_entries where cycle_id='${id(3)}'group by operation_id having sum(amount)<>0)x));`));
if(result.settlements!==1||result.applications!==2||result.paidContracts!==2||result.payments!==1||result.loanReceipts!==0||result.bank!==113722.97||result.principal!==0||result.unbalanced!==0)throw Error('Invariantes concurrentes no satisfechas.');

const racePrefix = crypto.randomUUID().slice(0, 8);
const raceId = n => id(n).replace(prefix, racePrefix);
const raceFixture = readFileSync('supabase/tests/database/settlement_interest_v12_test.sql', 'utf8')
  .split('-- Tests start here.')[0]
  .replace('create extension if not exists pgtap;', '')
  .replace('select no_plan();', '')
  .replaceAll('a1200000', racePrefix)
  .replaceAll('V12 synthetic', `V12 concurrency ${racePrefix}`)
  .replace('v12-exit@example.test', `v12-race-${racePrefix}@example.test`);
sql(raceFixture + `update public.cycles set closes_on='2026-12-31' where id='${raceId(3)}'; commit;`);
const racePre = `begin;set local natillera.civil_today='2026-12-05';set local request.jwt.claim.sub='${raceId(1)}';set local role authenticated;`;
const loan = sql(`select id from public.loan_contracts where cycle_id='${raceId(3)}';`);
const raceHash = sql(racePre + `select public.preview_member_settlement('${raceId(5)}','2026-12-05',0,0,0)->>'preview_hash';rollback;`);
const loanHash = sql(racePre + `select public.quote_loan_prepayment('${loan}','2026-12-05')->>'quote_hash';rollback;`);
const competing = await Promise.allSettled([
  concurrent(racePre + `select (public.confirm_member_settlement('${raceId(5)}','v12-race-final','2026-12-05',0,0,0,'${raceHash}')).id;commit;`),
  concurrent(racePre + `select (public.confirm_loan_prepayment('${loan}','v12-race-prepay','2026-12-05','${loanHash}')).id;commit;`)
]);
const rejected = competing.find(item => item.status === 'rejected');
if (competing.filter(item => item.status === 'fulfilled').length !== 1 ||
    !/previsualizacion esta obsoleta|Solo se cotizan prepagos de prestamos activos/.test(rejected?.reason.message ?? '')) {
  throw Error('El prepago y la compensación simultáneos deben producir un cierre comprobable.');
}
const race = JSON.parse(sql(`
  select jsonb_build_object(
    'receipts',(select count(*) from public.loan_payments where loan_id='${loan}'),
    'offsets',(select count(*) from public.member_settlement_debt_applications where loan_id='${loan}'),
    'admin',(select -sum(amount) from public.ledger_entries e join public.financial_operations o on o.id=e.operation_id where e.cycle_id='${raceId(3)}' and e.account='admin_payable' and o.operation_type in ('member_settlement_confirmed','loan_prepayment')),
    'fund',(select -sum(amount) from public.ledger_entries where cycle_id='${raceId(3)}' and account='member_loan_profit_fund'),
    'balance',public.loan_remaining_principal_at('${loan}','2026-12-05'),
    'unbalanced',(select count(*) from (select operation_id from public.ledger_entries where cycle_id='${raceId(3)}' group by operation_id having sum(amount)<>0) b)
  );`));
if (race.receipts + race.offsets !== 1 || race.admin !== 1500 || race.fund !== 13500 || race.balance !== 0 || race.unbalanced !== 0) {
  throw Error('El cierre concurrente no concilia con un único reconocimiento de intereses.');
}
mkdirSync('incoming/settlement-loans-2026-10-21',{recursive:true});writeFileSync('incoming/settlement-loans-2026-10-21/concurrency.json',JSON.stringify({status:'PASS',confirmationTransactions:2,paymentTransactions:2,...result,competingLoanClosure:race},null,2));
console.log('PASS: dos confirmaciones y dos pagos concurrentes producen una cuenta final, dos aplicaciones y un solo pago de 32.72.');
console.log('PASS: prepago y compensación concurrentes reconocen el interés una vez y dejan cartera en cero.');
