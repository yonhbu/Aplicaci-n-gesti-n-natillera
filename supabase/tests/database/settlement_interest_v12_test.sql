begin;
create extension if not exists pgtap;
select no_plan();
-- Synthetic TEST fixture. The browser runner reuses the setup before the test cases.
set local natillera.civil_today = '2026-12-19';
insert into auth.users(id, aud, role, email, created_at, updated_at)
values ('a1200000-0000-4000-8000-000000000001', 'authenticated', 'authenticated', 'v12-exit@example.test', now(), now());
insert into public.workspaces(id, name)
values ('a1200000-0000-4000-8000-000000000002', 'V12 synthetic SQL');
insert into public.workspace_users(workspace_id, user_id, role)
values ('a1200000-0000-4000-8000-000000000002', 'a1200000-0000-4000-8000-000000000001', 'admin');
insert into public.cycles(id, workspace_id, year, name, starts_on, closes_on, status, settlement_rules_version)
values ('a1200000-0000-4000-8000-000000000003', 'a1200000-0000-4000-8000-000000000002',
  2026, 'V12 synthetic', '2026-01-01', '2026-12-05', 'active', 'fin03-2026');
insert into public.members(id, workspace_id, display_name)
values ('a1200000-0000-4000-8000-000000000004', 'a1200000-0000-4000-8000-000000000002', 'Socia TEST V12');
insert into public.cycle_members(id, workspace_id, cycle_id, member_id, monthly_quota, participates_in_polla)
values ('a1200000-0000-4000-8000-000000000005', 'a1200000-0000-4000-8000-000000000002',
  'a1200000-0000-4000-8000-000000000003', 'a1200000-0000-4000-8000-000000000004', 100000, true);
set local request.jwt.claim.sub = 'a1200000-0000-4000-8000-000000000001';
select public.register_savings_contribution('a1200000-0000-4000-8000-000000000005',
  'v12-synthetic-saving', 1100000, '2026-01-05', 2026, 1, 'cash', 'manual');
select public.locate_unknown_liquidity('a1200000-0000-4000-8000-000000000003',
  'v12-synthetic-savings-location', '2026-01-05', 'cash', null, 1100000, 'Ahorro recibido en efectivo');
select public.create_bank_account('a1200000-0000-4000-8000-000000000003', 'Banco TEST V12', '', '');
select public.record_bank_interest_received('a1200000-0000-4000-8000-000000000003',
  (select id from public.bank_accounts where workspace_id = 'a1200000-0000-4000-8000-000000000002'),
  'v12-synthetic-yield', '2026-12-01', 28188.73, 0, 0, 'Ingreso bancario sintético');

-- Synthetic opening cash for the disbursements exercised below.
select public.create_b_operation(c.workspace_id, c.id, 'interest-test-cash-opening-1', 'legacy_opening', c.starts_on,
  'cycles', c.id, '{"source":"synthetic_cash_funding"}',
  '[{"account":"cash","amount":1200000,"liquidity_location":"cash"},{"account":"legacy_migration_equity","amount":-1200000}]')
from public.cycles c where c.id = 'a1200000-0000-4000-8000-000000000003';

select public.confirm_loan_disbursement(
  (public.create_loan_contract('a1200000-0000-4000-8000-000000000003', 'v12-one-month',
    'a1200000-0000-4000-8000-000000000004', null, null, 300000, 'fixed_interest', 'MONTHLY_FIXED', .05, 1, '2026-11-18')).id,
  'v12-synthetic-disbursement', '2026-11-18');

-- Tests start here.
set local role authenticated;

create function pg_temp.final_quote(cut date) returns jsonb language sql as $$
  select public.preview_member_settlement('a1200000-0000-4000-8000-000000000005', cut, 0, 0, 0)
$$;
create function pg_temp.loan_id(key text) returns uuid language sql as $$
  select id from public.loan_contracts
  where cycle_id = 'a1200000-0000-4000-8000-000000000003' and idempotency_key = key
$$;
create function pg_temp.add_loan(key text, method text, unit text, rate numeric, term integer, starts date)
returns uuid language sql as $$
  select (public.confirm_loan_disbursement((public.create_loan_contract(
    'a1200000-0000-4000-8000-000000000003', key, 'a1200000-0000-4000-8000-000000000004',
    null, null, 300000, method, unit, rate, term, starts)).id, key || '-disburse', starts)).id
$$;

set local natillera.civil_today = '2026-12-03';
create temp table v12_dayana_quote as select pg_temp.final_quote('2026-12-05') q;
select is((select q->>'net' from v12_dayana_quote), '793188.73', 'the reference case includes 15000 on the future cut');
select is((select q->>'recognized_yield' from v12_dayana_quote), '28188.73', 'bank yield is independent from loan interest');
select is((select q#>>'{debt_items,0,quote,scheduled_interest_pending}' from v12_dayana_quote), '0.00', 'first quota is still future');
select is((select q#>>'{debt_items,0,quote,interest_due_at_cut}' from v12_dayana_quote), '15000.00', 'first interest is required to cancel');
select is((select q#>>'{debt_items,0,quote,special_agreement_interest}' from v12_dayana_quote), '0.00', 'ordinary contractual interest is not P013');
select is((select (q->>'annual_admin_fee')::numeric from v12_dayana_quote), 20000::numeric, 'annual administration is separate');
select is((select q->>'transfer_amount' from v12_dayana_quote), '793189', 'existing transfer rounding still applies');
select throws_ok($$select public.confirm_member_settlement('a1200000-0000-4000-8000-000000000005',
  'v12-final', '2026-12-05', 0, 0, 0, (select q->>'preview_hash' from v12_dayana_quote))$$,
  'P0001', 'La fecha de corte futura solo se puede previsualizar.', 'future cut is simulation only');
set local natillera.civil_today = '2026-12-19';

savepoint three_credited_prizes;
select public.record_bank_opening('a1200000-0000-4000-8000-000000000003',
  (select id from public.bank_accounts where workspace_id='a1200000-0000-4000-8000-000000000002'),
  'v122-test-bank-opening','2026-01-01',1000000,'Synthetic payment funding');
select public.create_polla_activity('a1200000-0000-4000-8000-000000000003',2026,m,'Synthetic dated game '||m)
from generate_series(7,9) m;
select public.register_polla_contribution(a.id,'a1200000-0000-4000-8000-000000000005','v122-test-award-dues-'||a.period_month,
 10000,make_date(2026,a.period_month,1)) from public.polla_activities a where a.cycle_id='a1200000-0000-4000-8000-000000000003';
reset role;
with source as materialized (
 select a.*,public.create_b_operation(a.workspace_id,a.cycle_id,'v122-test-other-members-'||a.period_month,'polla_contribution',
  make_date(2026,a.period_month,1),'polla_activities',a.id,'{}',jsonb_build_array(
    jsonb_build_object('account','cash','amount',40000),
    jsonb_build_object('account','polla_pool','amount',-40000,'polla_activity_id',a.id))) operation
 from public.polla_activities a where a.cycle_id='a1200000-0000-4000-8000-000000000003'
)
insert into public.polla_contributions(workspace_id,cycle_id,activity_id,operation_id,idempotency_key,amount,paid_date,legacy_collective,legacy_id)
select workspace_id,cycle_id,id,(operation).id,'v122-test-collective-'||period_month,40000,make_date(2026,period_month,1),true,
 'v122-collective-'||period_month from source;
set local role authenticated;
select public.award_polla_prize_to_capital(a.id,'a1200000-0000-4000-8000-000000000005','v122-test-award-'||a.period_month,
 50000,d.day) from public.polla_activities a
join (values (7,'2026-12-02'::date),(8,'2026-12-04'::date),(9,'2026-12-05'::date)) d(month,day) on d.month=a.period_month
where a.cycle_id='a1200000-0000-4000-8000-000000000003';
create temp table v122_three_prizes as select pg_temp.final_quote('2026-12-05') q;
select is((select (q->>'capital_credits')::numeric from v122_three_prizes),135000::numeric,'the three funded awards add 135000 once');
select is((select jsonb_array_length(q->'credit_items') from v122_three_prizes),3,'the quote points to the three capital credits');
select is((select (q->>'pending_net_prizes')::numeric from v122_three_prizes),0::numeric,'the same prizes never enter pending cash');
select is((select (q->>'net')::numeric from v122_three_prizes),928188.73::numeric,'three prizes yield the verified final account');
select is((select q->>'close_order_blocker' from v122_three_prizes),'Primero confirme el reparto de rendimientos Pibank del cierre.',
 'preview exposes the same closing prerequisite as confirmation');
select throws_ok($$select public.confirm_member_settlement('a1200000-0000-4000-8000-000000000005',
 'v122-test-final-blocked','2026-12-05',0,0,0,(select q->>'preview_hash' from v122_three_prizes))$$,
 'P0001','Primero confirme el reparto de rendimientos Pibank del cierre.','official cut preserves the prerequisite');
create temp table v122_bank_quote as select public.preview_bank_yield_distribution('a1200000-0000-4000-8000-000000000003','2026-12-05') q;
select public.confirm_bank_yield_distribution('a1200000-0000-4000-8000-000000000003','2026-12-05','v122-test-bank-yield',
 (select q->>'preview_hash' from v122_bank_quote));
create temp table v122_ready_quote as select pg_temp.final_quote('2026-12-05') q;
select is((select (q->>'net')::numeric from v122_ready_quote),928188.73::numeric,'publishing bank yield moves it into capital exactly once');
create temp table v122_final_account as select (public.confirm_member_settlement('a1200000-0000-4000-8000-000000000005',
 'v122-test-final-prizes','2026-12-05',0,0,0,(select q->>'preview_hash' from v122_ready_quote))).*;
select is((select net_amount from v122_final_account),928188.73::numeric,'confirmed account equals the verified quote');
select is((select count(*) from public.member_capital_credits where cycle_id='a1200000-0000-4000-8000-000000000003' and source_type='polla_prize'),3::bigint,'confirmation never recreates the prize credits');
select lives_ok($$select public.pay_member_settlement((select id from v122_final_account),'v122-test-pay-prizes','2026-12-05',
 'bank',(select id from public.bank_accounts where workspace_id='a1200000-0000-4000-8000-000000000002'),'Synthetic verified destination')$$,
 'the quoted transfer can be paid atomically in TEST');
select is((select sum(amount) from public.ledger_entries where operation_id=(select paid_operation_id from public.member_settlements where id=(select id from v122_final_account)) and account='cash'),
 -928189::numeric,'the sole cash transfer uses the quoted rounding');
rollback to three_credited_prizes;

select is(pg_temp.final_quote(cut)#>'{debt_items,0,quote}',
  public.quote_loan_prepayment(pg_temp.loan_id('v12-one-month'), cut),
  'both channels return exactly the same loan quote for ' || cut)
from (values ('2026-12-05'::date), ('2026-12-18'), ('2026-12-19')) cuts(cut);
select is((pg_temp.final_quote('2026-12-18')#>>'{debt_items,0,quote,scheduled_interest_pending}')::numeric,
  15000::numeric, 'the quota matures on the due date');
select is((pg_temp.final_quote('2026-12-19')->>'loan_interest_due')::numeric, 15000::numeric,
  'a day after maturity does not create a second month of interest');

savepoint real_cash_comparison;
select is((public.confirm_loan_prepayment(pg_temp.loan_id('v12-one-month'), 'v12-cash-prepay', '2026-12-05',
  public.quote_loan_prepayment(pg_temp.loan_id('v12-one-month'), '2026-12-05')->>'quote_hash')).amount,
  315000::numeric, 'cash cancellation for the same cut collects exactly the quote');
select is((pg_temp.final_quote('2026-12-05')->>'debts')::numeric, 0::numeric, 'previous actual cancellation cannot be charged again');
rollback to real_cash_comparison;

savepoint partial_interest;
select public.record_loan_payment(pg_temp.loan_id('v12-one-month'), 'v12-partial-interest', '2026-12-02', 5000, 0, 5000, 'regular');
select is((pg_temp.final_quote('2026-12-05')->>'loan_interest_due')::numeric, 10000::numeric, 'only unpaid contractual interest is quoted');
select is((pg_temp.final_quote('2026-12-05')->>'loan_interest_satisfied')::numeric, 5000::numeric, 'the evidence includes the actual payment');
select throws_ok($$select public.confirm_member_settlement('a1200000-0000-4000-8000-000000000005',
  'v12-stale', '2026-12-05', 0, 0, 0, (select q->>'preview_hash' from v12_dayana_quote))$$,
  'P0001', 'La previsualizacion esta obsoleta; calcule de nuevo antes de confirmar.', 'later receipt invalidates the previously visible hash');
select public.reverse_financial_operation((select operation_id from public.loan_payments where idempotency_key = 'v12-partial-interest'),
  'v12-undo-interest', '2026-12-06', 'Anulación sintética');
select is((pg_temp.final_quote('2026-12-05')->>'loan_interest_due')::numeric, 10000::numeric, 'the historical simulation retains the receipt until its reversal');
select is(jsonb_array_length(pg_temp.final_quote('2026-12-05')->'loan_quote_blockers'), 1,
  'a compensating closure cannot be backdated across a reversal');
select is((pg_temp.final_quote('2026-12-06')->>'loan_interest_due')::numeric, 15000::numeric, 'the interest becomes outstanding upon reversal');
rollback to partial_interest;

savepoint all_methods;
select pg_temp.add_loan('v12-fixed-ea', 'fixed_interest', 'EA', .12, 1, '2026-11-18');
select pg_temp.add_loan('v12-only-ea', 'interest_only', 'EA', .12, 2, '2026-11-18');
select pg_temp.add_loan('v12-only-fixed', 'interest_only', 'MONTHLY_FIXED', .05, 2, '2026-11-18');
select pg_temp.add_loan('v12-amort-monthly', 'amortized', 'MONTHLY_FIXED', 0, 2, '2026-11-18');
select pg_temp.add_loan('v12-amort-ea', 'amortized', 'EA', .12, 2, '2026-11-18');
-- Positive MONTHLY_FIXED amortization comes from legacy contracts, outside native creation.
reset role;
update public.loan_contracts set rate_value = .015, prepayment_first_month_interest = 4500
where id = pg_temp.loan_id('v12-amort-monthly');
update public.loan_schedules set interest_due = 4500
where loan_id = pg_temp.loan_id('v12-amort-monthly') and installment_number = 1;
set local role authenticated;
select public.set_loan_settlement_agreement(pg_temp.loan_id('v12-only-fixed'), 'P013_FIRST_MONTH');
select public.record_loan_payment(pg_temp.loan_id('v12-only-fixed'), 'v12-p013-already-paid', '2026-12-02', 15000, 0, 15000, 'regular');
select is(jsonb_array_length(pg_temp.final_quote('2026-12-05')->'debt_items'), 6, 'all six method/rate combinations enter the same preview');
select is(public.quote_loan_prepayment(pg_temp.loan_id('v12-amort-ea'), '2026-12-05')->>'rule_version',
  'fin-qa008-ea-act365f-v1', 'only an amortized EA loan uses daily accrual');
select is((public.quote_loan_prepayment(pg_temp.loan_id('v12-amort-ea'), '2026-12-05')->>'interest_due')::numeric,
  round(300000 * (power(1.12::numeric, 17::numeric / 365) - 1), 2), 'amortized EA uses ACT/365F on the verified capital');
select is((public.quote_loan_prepayment(pg_temp.loan_id('v12-only-fixed'), '2026-12-05')->>'interest_due')::numeric,
  0::numeric, 'P013 interest satisfied in cash is not applied again');
select is((public.quote_loan_prepayment(pg_temp.loan_id('v12-amort-monthly'), '2026-12-05')->>'interest_due')::numeric,
  4500::numeric, 'legacy amortized monthly loan retains first contractual interest, not EA');
select is(item->'quote', public.quote_loan_prepayment((item->>'loan_id')::uuid, '2026-12-05'),
  'multiple-loan compensation preserves the entire shared quote')
from jsonb_array_elements(pg_temp.final_quote('2026-12-05')->'debt_items') item;
rollback to all_methods;

savepoint disputed_overdue;
select pg_temp.add_loan('v12-overdue-only', 'interest_only', 'MONTHLY_FIXED', .05, 3, '2026-09-04');
select throws_ok($$select public.quote_loan_prepayment(pg_temp.loan_id('v12-overdue-only'), '2026-12-05')$$,
  'P0001', 'El cronograma vencido supera el interes de cancelacion. Concilie la cobertura y el contrato antes de extinguir el prestamo.',
  'cancelling cannot silently waive matured interest beyond the first-month quote');
select is(jsonb_array_length(pg_temp.final_quote('2026-12-05')->'loan_quote_blockers'), 1, 'settlement discloses the same unresolved maturity');
select throws_ok($$select public.confirm_member_settlement('a1200000-0000-4000-8000-000000000005',
  'v12-disputed', '2026-12-05', 0, 0, 0, pg_temp.final_quote('2026-12-05')->>'preview_hash')$$,
  'P0001', null, 'even the matching provisional hash cannot close either loan');
select throws_ok($$select public.record_settlement_completion('a1200000-0000-4000-8000-000000000005',
  'v12-disputed-completion', '2026-12-05', 1, null, 'Pago sintético', '2026-12-05', 0, 0, 0,
  pg_temp.final_quote('2026-12-05')->>'preview_hash')$$, 'P0001', null, 'provisional numbers cannot authorize a complementary receipt');
select is((select status from public.loan_contracts where idempotency_key = 'v12-overdue-only'), 'active', 'the contested loan stays open');
select is((select count(*) from public.member_settlement_debt_applications where loan_id = pg_temp.loan_id('v12-overdue-only')), 0::bigint,
  'failed multi-loan confirmation records no partial closure');
rollback to disputed_overdue;

select throws_ok($$select public.confirm_member_settlement('a1200000-0000-4000-8000-000000000005',
  'v12-official-close', '2026-12-05', 0, 0, 0, (select q->>'preview_hash' from v12_dayana_quote))$$,
  'P0001', 'Primero confirme el reparto de rendimientos Pibank del cierre.', 'existing closing order still applies at the official cutoff');
-- Exercise posting with the same loan date in a cycle whose closing distributions are still future.
reset role;
update public.cycles set closes_on = '2026-12-31' where id = 'a1200000-0000-4000-8000-000000000003';
set local role authenticated;
create temp table v12_commit_quote as select pg_temp.final_quote('2026-12-05') q;
create temp table v12_confirmed as select (public.confirm_member_settlement('a1200000-0000-4000-8000-000000000005',
  'v12-final', '2026-12-05', 0, 0, 0, (select q->>'preview_hash' from v12_commit_quote))).*;
select is((select snapshot from v12_confirmed), (select q from v12_commit_quote), 'the exact verified snapshot is persisted');
select is((select sum(interest_amount) from public.member_settlement_debt_applications where loan_id = pg_temp.loan_id('v12-one-month')),
  15000::numeric, 'one recognized interest application');
select is((select sum(amount) from public.ledger_entries where operation_id = (select operation_id from v12_confirmed)), 0::numeric,
  'compensation journals balance');
select is((select sum(amount) from public.ledger_entries where operation_id = (select operation_id from v12_confirmed)
  and account = 'admin_payable'), -1500::numeric, 'interest administration is ten percent');
select is((select sum(amount) from public.ledger_entries where operation_id = (select operation_id from v12_confirmed)
  and account = 'member_loan_profit_fund'), -13500::numeric, 'interest fund is the remaining ninety percent');
select is((select sum(amount) from public.ledger_entries where operation_id = (select operation_id from v12_confirmed)
  and account = 'loans_receivable' and loan_id = pg_temp.loan_id('v12-one-month')), -300000::numeric,
  'receivable credit follows the individual loan');
select is((select count(*) from public.ledger_entries where operation_id = (select operation_id from v12_confirmed)
  and account = 'cash'), 0::bigint, 'compensation does not invent cash');
select is((select count(*) from public.loan_payments where loan_id = pg_temp.loan_id('v12-one-month')),
  0::bigint, 'compensation creates no cash receipt');
select is((select status from public.loan_schedule_progress where loan_id = pg_temp.loan_id('v12-one-month')),
  'cancelled', 'the settled schedule is no longer collectible');
select is((select interest_due from public.loan_schedules where loan_id = pg_temp.loan_id('v12-one-month')),
  15000::numeric, 'the original contractual schedule remains intact');
select is((public.confirm_member_settlement('a1200000-0000-4000-8000-000000000005', 'v12-final',
  '2026-12-05', 0, 0, 0, (select preview_hash from v12_confirmed))).id, (select id from v12_confirmed),
  'same key and quote recover the confirmed obligation');
select throws_ok($$select public.confirm_member_settlement('a1200000-0000-4000-8000-000000000005', 'v12-final',
  '2026-12-05', 0, 0, 1, (select preview_hash from v12_confirmed))$$, 'P0001', null, 'a changed retry is rejected');
select is((pg_temp.final_quote('2026-12-05')->>'debts')::numeric, 0::numeric, 'a previous compensation cannot create a second obligation');
savepoint residual_history;
reset role;
-- Simulate inconsistent legacy metadata. The fixture is rolled back after the check.
update public.member_settlement_debt_applications set interest_amount = 0 where loan_id = pg_temp.loan_id('v12-one-month');
update public.loan_contracts set status = 'active' where id = pg_temp.loan_id('v12-one-month');
set local role authenticated;
select ok((pg_temp.final_quote('2026-12-05')#>>'{loan_quote_blockers,0}') like '%compensacion anterior y un saldo residual%',
  'a previous compensation with a residual balance requires reconciliation');
rollback to residual_history;
select throws_ok($$select public.reverse_financial_operation((select operation_id from v12_confirmed),
  'v12-undo-confirmed', '2026-12-05', 'Anulación sintética')$$, 'P0001', null, 'direct reversal of the underlying obligation remains guarded');
select ok(not has_function_privilege('authenticated', 'public.loan_exit_quote(uuid,date)', 'EXECUTE'),
  'the private evidence calculator is inaccessible through PostgREST');
select * from finish();
rollback;
