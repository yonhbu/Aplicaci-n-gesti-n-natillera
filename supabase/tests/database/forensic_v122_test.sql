begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
set local natillera.civil_today='2026-12-07';
insert into auth.users(id,email) values ('a1220000-0000-4000-8000-000000000001','v122-prize@example.test');
insert into public.workspaces(id,name) values ('a1220000-0000-4000-8000-000000000002','Synthetic post-cut prize');
insert into public.workspace_users(workspace_id,user_id,role) values ('a1220000-0000-4000-8000-000000000002','a1220000-0000-4000-8000-000000000001','admin');
insert into public.cycles(id,workspace_id,year,name,starts_on,closes_on,status,settlement_rules_version) values
 ('a1220000-0000-4000-8000-000000000003','a1220000-0000-4000-8000-000000000002',2026,'Synthetic V12.2','2026-01-01','2026-12-05','active','fin03-2026');
insert into public.members(id,workspace_id,display_name) values ('a1220000-0000-4000-8000-000000000004','a1220000-0000-4000-8000-000000000002','Synthetic retired participant');
insert into public.cycle_members(id,workspace_id,cycle_id,member_id,monthly_quota,participates_in_polla) values
 ('a1220000-0000-4000-8000-000000000005','a1220000-0000-4000-8000-000000000002','a1220000-0000-4000-8000-000000000003','a1220000-0000-4000-8000-000000000004',100000,true);
set local request.jwt.claim.sub='a1220000-0000-4000-8000-000000000001';
set local role authenticated;
select public.create_bank_account('a1220000-0000-4000-8000-000000000003','Synthetic V12.2 bank','','');
select public.record_bank_opening('a1220000-0000-4000-8000-000000000003',(select id from public.bank_accounts where display_name='Synthetic V12.2 bank'),'synth-v122-bank','2026-01-01',500000,'Synthetic funding');
select public.register_savings_contribution('a1220000-0000-4000-8000-000000000005','synth-v122-savings',100000,'2026-03-05',2026,3,'cash','manual');
select public.create_polla_activity('a1220000-0000-4000-8000-000000000003',2026,m,'Synthetic fixture Polla '||m)
 from generate_series(5,9) m;
select public.register_polla_contribution(id,'a1220000-0000-4000-8000-000000000005','synth-v122-contribution-'||period_month,10000,make_date(2026,period_month,2))
 from public.polla_activities where cycle_id='a1220000-0000-4000-8000-000000000003';
select public.award_polla_prize(id,'a1220000-0000-4000-8000-000000000005','synth-v122-prize-before',10000,'2026-05-04')
 from public.polla_activities where cycle_id='a1220000-0000-4000-8000-000000000003' and period_month=5;
select public.award_polla_prize_to_capital(id,'a1220000-0000-4000-8000-000000000005','synth-v122-prize-credited',10000,'2026-06-04')
 from public.polla_activities where cycle_id='a1220000-0000-4000-8000-000000000003' and period_month=6;
create temporary table before_settlement as select public.preview_member_settlement('a1220000-0000-4000-8000-000000000005','2026-10-21',0,0,0) q;
select public.confirm_member_settlement('a1220000-0000-4000-8000-000000000005','synth-v122-settlement','2026-10-21',0,0,0,(select q->>'preview_hash' from before_settlement));
select public.pay_member_settlement(id,'synth-v122-settle-paid','2026-10-22','bank',(select id from public.bank_accounts where display_name='Synthetic V12.2 bank'),'Synthetic payment evidence') from public.member_settlements
 where idempotency_key='synth-v122-settlement';
select public.award_polla_prize(id,'a1220000-0000-4000-8000-000000000005','synth-v122-prize-after-'||period_month,10000,'2026-12-02')
 from public.polla_activities where cycle_id='a1220000-0000-4000-8000-000000000003' and period_month in (7,8,9);
create temporary table paid_snapshot as select to_jsonb(s) payload from public.member_settlements s where idempotency_key='synth-v122-settlement';
-- Assertions start here. The browser reuses only the isolated synthetic setup.
select lives_ok($$select public.reverse_polla_prize((select id from public.polla_prizes where idempotency_key='synth-v122-prize-after-7'),'synth-v122-reverse','2026-12-07','Synthetic no dependency')$$,
 'pending prize verified after settlement cut can be reversed');
select is((select status from public.polla_prizes where idempotency_key='synth-v122-prize-after-7'),'reversed','post-cut award neutralized');
select is((select to_jsonb(s) from public.member_settlements s where idempotency_key='synth-v122-settlement'), (select payload from paid_snapshot),
 'previous paid settlement remains byte-equivalent in its JSON representation');
select is(public.polla_prize_reversal_status((select id from public.polla_prizes where idempotency_key='synth-v122-prize-after-7'),'synth-v122-reverse'),
 'posted','lost response recovered by original reference');
select is(public.polla_prize_reversal_status((select id from public.polla_prizes where idempotency_key='synth-v122-prize-after-7'),'synth-v122-another-key'),
 'already_reversed','a second reference cannot reverse the same award');
select lives_ok($$select public.reverse_polla_prize((select id from public.polla_prizes where idempotency_key='synth-v122-prize-after-7'),'synth-v122-reverse','2026-12-07','Synthetic no dependency')$$,
 'an exact retry returns the same operation');
select is((select count(*) from public.financial_operations where idempotency_key='synth-v122-reverse'),1::bigint,'one reversal and one key');
select is((select count(*) from public.ledger_entries e join public.financial_operations o on o.id=e.operation_id where o.idempotency_key='synth-v122-reverse' and e.account='cash'),
 0::bigint,'undoing the independent pending award does not move cash');
select is((select sum(e.amount) from public.ledger_entries e join public.financial_operations o on o.id=e.operation_id where o.idempotency_key='synth-v122-reverse' and e.account='polla_pool'),
 -10000::numeric,'the whole gross prize is restored to its pool');
select throws_ok($$select public.reverse_polla_prize((select id from public.polla_prizes where idempotency_key='synth-v122-prize-before'),'synth-v122-linked-reverse','2026-12-07','Synthetic prior pending')$$,
 'P1221',null,'an applied pre-cut prize is dependent');
select throws_ok($$select public.reverse_polla_prize((select id from public.polla_prizes where idempotency_key='synth-v122-prize-credited'),'synth-v122-credit-reverse','2026-12-07','Synthetic credit consumed')$$,
 'P1221',null,'a credit included in the snapshot remains protected');
select public.pay_polla_prize((select id from public.polla_prizes where idempotency_key='synth-v122-prize-after-8'),'synth-v122-delivery','2026-12-07','bank',
 (select id from public.bank_accounts where display_name='Synthetic V12.2 bank'));
select throws_ok($$select public.reverse_polla_prize((select id from public.polla_prizes where idempotency_key='synth-v122-prize-after-8'),'synth-v122-delivery-undo','2026-12-07','Synthetic bank delivery')$$,
 'P1221',null,'a post-cut bank delivery requires its own reconciliation');
savepoint withdrawn_commission;
reset role;
select public.create_b_operation('a1220000-0000-4000-8000-000000000002','a1220000-0000-4000-8000-000000000003','synth-v122-withdrawal','admin_withdrawal','2026-12-07',
 'admin_withdrawals',null,'{}','[{"account":"cash","amount":-1},{"account":"admin_payable","amount":1}]');
set local role authenticated;
select throws_ok($$select public.reverse_polla_prize((select id from public.polla_prizes where idempotency_key='synth-v122-prize-after-9'),'synth-v122-commission-undo','2026-12-07','Synthetic not attributed')$$,
 'P1222',null,'a later unallocated withdrawal requires proof of the commission retained');
rollback to withdrawn_commission;
select throws_ok($$select public.reverse_polla_prize((select id from public.polla_prizes where idempotency_key='synth-v122-prize-after-9'),'synth-v122-backdate','2026-12-01','Synthetic invalid date')$$,
 'P0001','El reverso no puede ser anterior al registro.','recognition follows the original operation date');
create temporary table v122_subject as select id from public.polla_prizes where idempotency_key='synth-v122-prize-after-9';
set local request.jwt.claim.sub='a1220000-0000-4000-8000-000000000099';
select throws_ok($$select public.polla_prize_reversal_status((select id from v122_subject),'synth-v122-reverse')$$,
 '42501',null,'an unrelated identity cannot look up a prize reversal');
select throws_ok($$select public.reverse_polla_prize((select id from v122_subject),'synth-v122-unprivileged','2026-12-07','Synthetic foreign tenant')$$,
 'P0001',null,'an unrelated identity cannot reverse a prize');
set local request.jwt.claim.sub='a1220000-0000-4000-8000-000000000001';
select ok(not has_function_privilege('anon','public.pay_member_settlement(uuid,text,date,text,uuid,text)','execute'),
 'anonymous role cannot invoke financial payout');
select ok(has_function_privilege('authenticated','public.pay_member_settlement(uuid,text,date,text,uuid,text)','execute'),
 'authenticated permission reaches the workspace guard');
create temporary table v122_unfunded as select id from public.create_loan_contract('a1220000-0000-4000-8000-000000000003',
 'synth-v122-large-loan',null,'Synthetic unfunded borrower',null,10000000,'amortized','MONTHLY_FIXED',0,1,'2026-11-01');
select throws_ok($$select public.confirm_loan_disbursement((select id from v122_unfunded),'synth-v122-no-cash','2026-12-01')$$,
 'P1224','La ubicacion de desembolso no tiene fondos suficientes.','a loan cannot create a cash deficit');
select is((select status from public.loan_contracts where id=(select id from v122_unfunded)),'draft','rejecting an unfunded disbursement preserves the draft');
create temporary table v122_backdated as select id from public.create_loan_contract('a1220000-0000-4000-8000-000000000003',
 'synth-v122-older-loan',null,'Synthetic backdated loan',null,480000,'amortized','MONTHLY_FIXED',0,1,'2026-01-05');
select throws_ok($$select public.confirm_located_loan_disbursement((select id from v122_backdated),'synth-v122-future-deficit','2026-01-05','bank',
 (select id from public.bank_accounts where display_name='Synthetic V12.2 bank'))$$,'P1224',null,
 'an older source with enough money then cannot leave a later posted deficit');
create temporary table v122_bank_loan as select id from public.create_loan_contract('a1220000-0000-4000-8000-000000000003',
 'synth-v122-bank-loan',null,'Synthetic bank loan',null,100000,'amortized','MONTHLY_FIXED',0,1,'2026-11-01');
select lives_ok($$select public.confirm_located_loan_disbursement((select id from v122_bank_loan),'synth-v122-bank-disburse','2026-11-01','bank',
 (select id from public.bank_accounts where display_name='Synthetic V12.2 bank'))$$,'bank origin records a funded disbursement');
select lives_ok($$select public.confirm_located_loan_disbursement((select id from v122_bank_loan),'synth-v122-bank-disburse','2026-11-01','bank',
 (select id from public.bank_accounts where display_name='Synthetic V12.2 bank'))$$,'same source and key are idempotent');
select throws_ok($$select public.confirm_loan_disbursement((select id from v122_bank_loan),'synth-v122-bank-disburse','2026-11-01')$$,'P0001',null,
 'the same key cannot change the source to cash');
select is((select sum(e.amount) from public.ledger_entries e join public.financial_operations o on o.id=e.operation_id
 where o.idempotency_key='synth-v122-bank-disburse' and e.account='cash' and e.liquidity_location='bank' and e.bank_account_id is not null),
 -100000::numeric,'only the verified bank source funds the disbursement');
select is((select count(*) from public.financial_operations where idempotency_key='synth-v122-bank-disburse'),1::bigint,'one outflow operation');
select is((select count(*) from (select operation_id from public.ledger_entries where cycle_id='a1220000-0000-4000-8000-000000000003' group by operation_id having sum(amount)<>0) d),
 0::bigint,'every synthetic operation balances individually');
reset role;
update public.cycles set status='closed' where id='a1220000-0000-4000-8000-000000000003';
insert into public.cycles(id,workspace_id,year,name,starts_on,closes_on,status) values
 ('a1220000-0000-4000-8000-000000000013','a1220000-0000-4000-8000-000000000002',2027,'Synthetic next cycle','2027-01-01','2027-12-31','active');
insert into public.cycle_members(id,workspace_id,cycle_id,member_id,monthly_quota,participates_in_polla) values
 ('a1220000-0000-4000-8000-000000000015','a1220000-0000-4000-8000-000000000002','a1220000-0000-4000-8000-000000000013','a1220000-0000-4000-8000-000000000004',100000,true);
set local natillera.civil_today='2027-01-15';
set local role authenticated;
select throws_ok($$select public.reverse_polla_prize((select id from v122_subject),'synth-v122-closed-cycle','2026-12-07','Synthetic closed cycle')$$,
 'P0001','El ciclo debe estar activo para revertir.','a closed cycle refuses new financial changes');
select lives_ok($$select public.register_monthly_member_receipt('a1220000-0000-4000-8000-000000000015',1,'2027-01-07',110000,
 'automatic','cash',null,100000,10000,'synth-v122-first-receipt')$$,'the synthetic 2027 cycle starts with its own receipt');
select is((select array_agg(e.amount order by e.account) from public.ledger_entries e join public.financial_operations o on o.id=e.operation_id
 where o.idempotency_key='synth-v122-first-receipt' and e.cycle_id='a1220000-0000-4000-8000-000000000013'),
 array[110000,-10000,-100000]::numeric[],'2027 partitions one receipt between cash, Polla and savings');
select is((select to_jsonb(s) from public.member_settlements s where idempotency_key='synth-v122-settlement'),(select payload from paid_snapshot),
 'the new cycle does not reproduce legacy awards or change the paid snapshot');
select * from finish();
rollback;
