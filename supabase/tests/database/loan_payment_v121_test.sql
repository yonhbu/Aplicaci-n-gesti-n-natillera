begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
set local natillera.civil_today='2026-12-20';
insert into auth.users(id,email) values
('b1210000-0000-4000-8000-000000000001','synthetic-payment@example.test'),
('b1210000-0000-4000-8000-000000000099','synthetic-outsider@example.test');
insert into public.workspaces(id,name) values('b1210000-0000-4000-8000-000000000002','Synthetic last installment pgTAP');
insert into public.workspace_users(workspace_id,user_id,role) values('b1210000-0000-4000-8000-000000000002','b1210000-0000-4000-8000-000000000001','admin');
insert into public.cycles(id,workspace_id,year,name,starts_on,closes_on,status) values('b1210000-0000-4000-8000-000000000003','b1210000-0000-4000-8000-000000000002',2026,'Synthetic payment','2026-01-01','2026-12-31','active');
insert into public.members(id,workspace_id,display_name) values('b1210000-0000-4000-8000-000000000004','b1210000-0000-4000-8000-000000000002','Synthetic borrower');
insert into public.cycle_members(id,workspace_id,cycle_id,member_id,monthly_quota) values('b1210000-0000-4000-8000-000000000005','b1210000-0000-4000-8000-000000000002','b1210000-0000-4000-8000-000000000003','b1210000-0000-4000-8000-000000000004',10000);
create temp table fixture_contracts (id uuid, tag text, principal numeric, has_source boolean);
insert into fixture_contracts values
('b1210000-0000-4000-8000-000000000006','exact',1300000,true),
('b1210000-0000-4000-8000-000000000007','positive',1300002,true),
('b1210000-0000-4000-8000-000000000008','unverified',1300000,false),
('b1210000-0000-4000-8000-000000000009','standard',1300001,true);
grant select on fixture_contracts to authenticated;

insert into public.loan_contracts(id,workspace_id,cycle_id,idempotency_key,borrower_member_id,principal,method,rate_unit,rate_value,term_months,start_date,status,legacy_id,legacy_paid_capital_amount,legacy_paid_interest_amount,created_by)
select id,'b1210000-0000-4000-8000-000000000002','b1210000-0000-4000-8000-000000000003','contract-'||tag,'b1210000-0000-4000-8000-000000000004',principal,
 'amortized','MONTHLY_FIXED',.039651,10,'2026-02-15','active','TEST-'||tag,855692,264308,'b1210000-0000-4000-8000-000000000001'
from fixture_contracts;

insert into public.loan_schedules(workspace_id,cycle_id,loan_id,installment_number,due_date,principal_due,interest_due,legacy_declared_paid,status)
select 'b1210000-0000-4000-8000-000000000002','b1210000-0000-4000-8000-000000000003',l.id,
 v.n,('2026-02-15'::date+make_interval(months=>v.n))::date,v.cap,160000-v.cap,v.n<=7,case when v.n<=7 then 'paid' else 'projected' end
from fixture_contracts l cross join (values(1,108454),(2,112754),(3,117225),(4,121873),(5,126705),
 (6,131729),(7,136952),(8,142383),(9,148028),(10,153898)) v(n,cap);

insert into public.legacy_operational_import_batches(id,workspace_id,cycle_id,json_sha256,csv_sha256,payload_sha256,status,counts,totals)
values('b1210000-0000-4000-8000-000000000010','b1210000-0000-4000-8000-000000000002','b1210000-0000-4000-8000-000000000003',repeat('1',64),repeat('2',64),repeat('3',64),'imported','{}','{}');

insert into public.legacy_operational_import_mappings(workspace_id,cycle_id,batch_id,source_type,source_id,target_table,target_id,payload)
select 'b1210000-0000-4000-8000-000000000002','b1210000-0000-4000-8000-000000000003','b1210000-0000-4000-8000-000000000010',
 'loan','TEST-'||tag,'loan_contracts',id,jsonb_build_object('scheduledPayment','160000.00','principal',to_char(principal,'FM999999999999990.00'),'termMonths',10)
from fixture_contracts where has_source;

set local request.jwt.claim.sub='b1210000-0000-4000-8000-000000000001';
select public.create_b_operation('b1210000-0000-4000-8000-000000000002','b1210000-0000-4000-8000-000000000003','opening-'||tag,'legacy_opening','2026-02-15','loan_contracts',id,'{}',
 jsonb_build_array(jsonb_build_object('account','loans_receivable','amount',principal-855692,'loan_id',id),
 jsonb_build_object('account','legacy_migration_equity','amount',855692-principal,'loan_id',id))) from fixture_contracts;
set local role authenticated;
select public.create_bank_account('b1210000-0000-4000-8000-000000000003','Synthetic recipient','','');
select public.record_loan_payment(id,'oct-'||tag,'2026-10-15',160000,142383,17617,'regular') from fixture_contracts;
select public.record_loan_payment(id,'nov-'||tag,'2026-11-11',160000,148028,11972,'regular') from fixture_contracts;
-- Assertions start here. E2E uses the same fixture with isolated IDs.
select is(public.loan_remaining_principal_at((select id from fixture_contracts where tag='exact'),'2026-12-15'),153897::numeric,'capital conciliado');
select is((select principal_due from public.loan_schedules where installment_number=10 and loan_id=(select id from fixture_contracts where tag='exact')),153898::numeric,'original imported principal preserved');
select is((public.quote_legacy_final_loan_installment((select id from fixture_contracts where tag='exact'),'2026-12-15')->>'amount')::numeric,160000::numeric,'exact fixed installment amount');
select is((public.quote_legacy_final_loan_installment((select id from fixture_contracts where tag='exact'),'2026-12-14')->>'interest')::numeric,6103::numeric,'regular installment before due preserves verified contractual total');
select is((public.quote_legacy_final_loan_installment((select id from fixture_contracts where tag='exact'),'2026-12-16')->>'interest')::numeric,6103::numeric,'regular installment after due preserves verified contractual total');
select is((public.quote_legacy_final_loan_installment((select id from fixture_contracts where tag='positive'),'2026-12-15')->>'interest')::numeric,6101::numeric,'positive principal difference lowers closing remainder instead of leaving capital outstanding');
select is(public.quote_legacy_final_loan_installment((select id from fixture_contracts where tag='standard'),'2026-12-15'),null::jsonb,'ordinary final installment follows the original route');
select is((public.quote_legacy_final_loan_installment((select id from fixture_contracts where tag='unverified'),'2026-12-15')->>'verified')::boolean,false,'missing import evidence cannot authorize a reallocation');
select throws_ok($$select public.record_loan_payment((select id from fixture_contracts where tag='unverified'),'no-source','2026-12-15',159999,153897,6102,'regular')$$,'P1201','La ultima cuota importada requiere conciliacion de capital.','no artificial closure without evidence');
select throws_ok($$select public.record_loan_payment((select id from fixture_contracts where tag='exact'),'old-split','2026-12-15',160000,153898,6102,'regular')$$,'P1202','El cobro no coincide con la ultima cuota cotizada.','old schedule split is rejected');
select throws_ok($$select public.record_loan_payment((select id from fixture_contracts where tag='exact'),'short','2026-12-15',159999,153897,6102,'regular')$$,'P1202','El cobro no coincide con la ultima cuota cotizada.','no underpayment closes the verified contract');
select throws_ok($$select public.record_loan_payment((select id from fixture_contracts where tag='exact'),'over','2026-12-15',160001,153897,6104,'regular')$$,'P1202','El cobro no coincide con la ultima cuota cotizada.','no excess becomes interest');
select is(public.loan_payment_attempt_status((select id from fixture_contracts where tag='exact'),'short'),'absent','reject leaves no receipt');
select lives_ok($$select public.record_loan_payment((select id from fixture_contracts where tag='positive'),'partial-payment','2026-12-14',10000,5000,5000,'regular')$$,'partial remains open with exact applications');
select is((public.quote_legacy_final_loan_installment((select id from fixture_contracts where tag='positive'),'2026-12-16')->>'amount')::numeric,150000::numeric,'partial amount counted once');
select lives_ok($$select public.record_loan_payment((select id from fixture_contracts where tag='positive'),'late-payment','2026-12-16',150000,148899,1101,'regular')$$,'late last payment closes the residual after partial receipt');
select lives_ok($$select public.record_noted_loan_payment((select id from fixture_contracts where tag='exact'),'exact-final','2026-12-15',160000,153897,6103,'regular',(select id from bank_accounts where display_name='Synthetic recipient'),null,'Last installment')$$,'verified exact payment works through the same RPC and bank destination as the UI');
select lives_ok($$select public.record_noted_loan_payment((select id from fixture_contracts where tag='exact'),'exact-final','2026-12-15',160000,153897,6103,'regular',(select id from bank_accounts where display_name='Synthetic recipient'),null,'Last installment')$$,'same key is idempotent after loan closes');
select is(public.loan_payment_attempt_status((select id from fixture_contracts where tag='exact'),'exact-final'),'posted','lost acknowledgment can be recovered without reposting');
select is(public.loan_payment_attempt_status((select id from fixture_contracts where tag='positive'),'exact-final'),'conflict','key cannot masquerade as receipt of another loan');
select is((select count(*) from public.loan_payments where idempotency_key='exact-final'),1::bigint,'one receipt');
select is((select status from public.loan_contracts where id=(select id from fixture_contracts where tag='exact')),'paid','loan closed');
select is(public.loan_remaining_principal_at((select id from fixture_contracts where tag='exact'),'2026-12-15'),0::numeric,'capital extinguished');
select is((select status from public.loan_schedule_progress where installment_number=10 and loan_id=(select id from fixture_contracts where tag='exact')),'paid','schedule closes based on verified application');
select is((select sum(a.capital_amount+a.interest_amount) from public.loan_payment_applications a join public.loan_payments p on p.id=a.payment_id where p.idempotency_key='exact-final' and a.schedule_id is not null),160000::numeric,'the whole amount is assigned once to the final installment');
select is((select a.final_installment_evidence->>'rule' from public.loan_payment_applications a join public.loan_payments p on p.id=a.payment_id where p.idempotency_key='exact-final'),'legacy-fixed-installment-final-v1','evidence persists with the verified installment');
select is((select sum(e.amount) from public.ledger_entries e join public.financial_operations o on o.id=e.operation_id where o.idempotency_key='exact-final'),0::numeric,'receipt ledger balances');
select is((select sum(e.amount) from public.ledger_entries e join public.financial_operations o on o.id=e.operation_id where o.idempotency_key='exact-final' and e.account='admin_payable'),-610.30::numeric,'10 percent administration');
select is((select sum(e.amount) from public.ledger_entries e join public.financial_operations o on o.id=e.operation_id where o.idempotency_key='exact-final' and e.account='member_loan_profit_fund'),-5492.70::numeric,'90 percent members');
select is((select sum(e.amount) from public.ledger_entries e join public.financial_operations o on o.id=e.operation_id where o.idempotency_key='exact-final:bank' and e.liquidity_location='bank'),160000::numeric,'selected destination receives exact amount');
select lives_ok($$select public.reverse_financial_operation((select operation_id from public.loan_payments where idempotency_key='exact-final'),'exact-reverse','2026-12-16','Synthetic reversal control')$$,'reverse bank receipt and close');
select is(public.loan_payment_attempt_status((select id from fixture_contracts where tag='exact'),'exact-final'),'reversed','old retry cannot restore a reversed receipt');
select is((select status from public.loan_schedule_progress where installment_number=10 and loan_id=(select id from fixture_contracts where tag='exact')),'projected','reversal reopens the original projection');
select is((public.quote_legacy_final_loan_installment((select id from fixture_contracts where tag='exact'),'2026-12-16')->>'amount')::numeric,160000::numeric,'reversal restores amount at the effective date');
reset role;
insert into public.loan_contracts(id,workspace_id,cycle_id,idempotency_key,borrower_member_id,principal,method,rate_unit,rate_value,term_months,start_date,status,legacy_id,legacy_paid_capital_amount,legacy_paid_interest_amount,created_by)
values('b1210000-0000-4000-8000-000000000011','b1210000-0000-4000-8000-000000000002','b1210000-0000-4000-8000-000000000003','contract-zero','b1210000-0000-4000-8000-000000000004',1600000,
 'amortized','MONTHLY_FIXED',0,7,'2026-05-05','active','TEST-zero',1371426,0,'b1210000-0000-4000-8000-000000000001');
insert into public.loan_schedules(workspace_id,cycle_id,loan_id,installment_number,due_date,principal_due,interest_due,legacy_declared_paid,status)
select 'b1210000-0000-4000-8000-000000000002','b1210000-0000-4000-8000-000000000003','b1210000-0000-4000-8000-000000000011',
 n,('2026-05-05'::date+make_interval(months=>n))::date,228571,0,n<7,case when n<7 then 'paid' else 'projected' end
from generate_series(1,7) n;
insert into public.legacy_operational_import_mappings(workspace_id,cycle_id,batch_id,source_type,source_id,target_table,target_id,payload)
values('b1210000-0000-4000-8000-000000000002','b1210000-0000-4000-8000-000000000003','b1210000-0000-4000-8000-000000000010',
 'loan','TEST-zero','loan_contracts','b1210000-0000-4000-8000-000000000011','{"scheduledPayment":"228571.00","principal":"1600000.00","termMonths":7,"monthlyRate":"0.00000000"}');
select public.create_b_operation('b1210000-0000-4000-8000-000000000002','b1210000-0000-4000-8000-000000000003','opening-zero','legacy_opening','2026-05-05','loan_contracts','b1210000-0000-4000-8000-000000000011','{}',
 '[{"account":"loans_receivable","amount":228574,"loan_id":"b1210000-0000-4000-8000-000000000011"},{"account":"legacy_migration_equity","amount":-228574,"loan_id":"b1210000-0000-4000-8000-000000000011"}]');
set local role authenticated;
select is((public.quote_legacy_final_loan_installment('b1210000-0000-4000-8000-000000000011','2026-12-05')->>'amount')::numeric,228574::numeric,'zero-rate contract keeps full principal despite rounded equal installment');
select lives_ok($$select public.record_loan_payment('b1210000-0000-4000-8000-000000000011','zero-partial','2026-12-05',228571,228571,0,'regular')$$,'zero-rate payment of old projected amount is partial');
select is((select status from public.loan_schedule_progress where loan_id='b1210000-0000-4000-8000-000000000011' and installment_number=7),'projected','rounded projected installment does not hide residual');
select is((public.quote_legacy_final_loan_installment('b1210000-0000-4000-8000-000000000011','2026-12-05')->>'amount')::numeric,3::numeric,'remaining principal is visible and no interest is created');
select lives_ok($$select public.record_loan_payment('b1210000-0000-4000-8000-000000000011','zero-final','2026-12-05',3,3,0,'regular')$$,'zero-interest residual applied as capital');
select is((select status from public.loan_schedule_progress where loan_id='b1210000-0000-4000-8000-000000000011' and installment_number=7),'paid','zero-rate loan and final installment close together');
set local request.jwt.claim.sub='b1210000-0000-4000-8000-000000000099';
select throws_ok($$select public.loan_payment_attempt_status((select id from fixture_contracts where tag='exact'),'exact-final')$$,'42501','No tiene permiso sobre este prestamo.','attempt lookup enforces workspace permissions');
select * from finish();
rollback;
