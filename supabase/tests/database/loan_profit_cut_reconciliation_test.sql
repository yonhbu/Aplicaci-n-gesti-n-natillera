begin;
create extension if not exists pgtap;
select no_plan();
set local natillera.civil_today = '2026-12-05';
set local request.jwt.claim.sub = 'd2100000-0000-4000-8000-000000000001';
insert into auth.users(id,aud,role,email,created_at,updated_at)
values(auth.uid(),'authenticated','authenticated','profit-cut-test@example.test',now(),now());

-- BEGIN SYNTHETIC SETUP
-- Synthetic workspaces. No production data or business identifiers are loaded.
create temp table cases (name text primary key, workspace_id uuid, cycle_id uuid);
create temp table people (case_name text, rank integer, member_id uuid, cycle_member_id uuid);
create function pg_temp.seed(p_name text, p_collective integer, p_fixed boolean default false)
returns void language plpgsql as $$
declare
  ws uuid; cy uuid; mem uuid; cm uuid; i integer;
begin
  insert into public.workspaces(name) values('Profit cutoff ' || p_name || ' ' || auth.uid()) returning id into ws;
  insert into public.workspace_users(workspace_id,user_id,role) values(ws,auth.uid(),'admin');
  insert into public.cycles(workspace_id,year,name,starts_on,closes_on,status,settlement_rules_version)
  values(ws,2026,p_name,'2026-01-01','2026-12-05','active','fin03-2026') returning id into cy;
  insert into cases values(p_name,ws,cy);
  for i in 1..p_collective + p_fixed::integer loop
    insert into public.members(workspace_id,display_name)
    values(ws,'Synthetic ' || lpad(i::text,2,'0')) returning id into mem;
    insert into public.cycle_members(workspace_id,cycle_id,member_id,monthly_quota,participates_in_polla,participates_in_loan_profit)
    values(ws,cy,mem,100000,i<=p_collective,i<=p_collective) returning id into cm;
    insert into people values(p_name,i,mem,cm);
  end loop;
end $$;

create function pg_temp.interest(p_name text,p_key text,p_date date,p_interest numeric,p_settlement uuid default null)
returns uuid language plpgsql as $$
declare c cases; admin numeric := round(p_interest*.1,2); op uuid;
begin
  select * into strict c from cases where name=p_name;
  select id into op from public.create_b_operation(c.workspace_id,c.cycle_id,p_name||'-'||p_key,
    case when p_settlement is null then 'loan_payment' else 'member_settlement_confirmed' end,
    p_date,case when p_settlement is null then 'cycles' else 'member_settlements' end,coalesce(p_settlement,c.cycle_id),'{}',
    jsonb_build_array(
      jsonb_build_object('account',case when p_settlement is null then 'cash' else 'legacy_migration_equity' end,'amount',p_interest),
      jsonb_build_object('account','admin_payable','amount',-admin),
      jsonb_build_object('account','member_loan_profit_fund','amount',admin-p_interest)
    ));
  return op;
end $$;

create function pg_temp.paid_freeze(p_name text,p_rank integer,p_frozen numeric,p_ea numeric,p_compensated numeric default 0)
returns void language plpgsql as $$
declare c cases; p people; st uuid;
begin
  select * into strict c from cases where name=p_name;
  select * into strict p from people where case_name=p_name and rank=p_rank;
  insert into public.member_settlements(workspace_id,cycle_id,cycle_member_id,member_id,idempotency_key,cut_date,status,
    snapshot,preview_hash,net_amount,transfer_amount,rounding_adjustment,created_by,paid_at)
  values(c.workspace_id,c.cycle_id,p.cycle_member_id,p.member_id,p_name||'-freeze-'||p_rank,'2026-10-21','paid',
    jsonb_build_object('loan_profit_frozen',p_frozen,'loan_profit_ea_charge',p_ea,'loan_interest_due',p_compensated),
    'synthetic-paid-snapshot',0,0,0,auth.uid(),'2026-10-21') returning id into st;
  if p_compensated>0 then
    update public.member_settlements
    set operation_id=pg_temp.interest(p_name,'settlement-interest','2026-10-21',p_compensated,st)
    where id=st;
  end if;
  update public.cycle_members set savings_status='withdrawn' where id=p.cycle_member_id;
end $$;

select pg_temp.seed('reproduction',10,true);
-- One savings-only member. Inverse formulas set the chronological EA at the withdrawal to
-- 5,248.46 and December EA to 162,507.51. Savings dates and principal are synthetic.
do $$
declare
  cm uuid := (select cycle_member_id from people where case_name='reproduction' and rank=11);
  a numeric := round(5248.46/(power(1.12::numeric,30.0/365)-1),2);
  b numeric := round((162507.51-a*(power(1.12::numeric,75.0/365)-1))/(power(1.12::numeric,40.0/365)-1),2);
begin
  perform public.register_savings_contribution(cm,'repro-ea-contribution-1',a,'2026-09-21',2026,9,'cash','manual');
  perform public.register_savings_contribution(cm,'repro-ea-contribution-2',b,'2026-10-26',2026,10,'cash','manual');
end $$;
select pg_temp.interest('reproduction','opening-interest','2026-09-01',1111111.11);
select pg_temp.paid_freeze('reproduction',10,99475.15,524.85,25000);
select pg_temp.paid_freeze('reproduction',1,101725.16,0);
select pg_temp.interest('reproduction','late-interest','2026-12-01',721297.89);
-- END SYNTHETIC SETUP
create temp table paid_before as
select s.* from public.member_settlements s join cases c on c.cycle_id=s.cycle_id where c.name='reproduction';

create temp table repro as
select public.preview_loan_profit_periods(cycle_id,'2026-12-05') p from cases where name='reproduction';

select is((select (p->>'fund_total')::numeric from repro),1671668.10::numeric,'reproduces the exact loan profit fund');
select is((select (p->>'ea_obligation')::numeric from repro),162507.51::numeric,'reproduces the exact total EA obligation');
select is((select (p->>'fund_total')::numeric - (p->>'ea_obligation')::numeric - (p->>'collective_total')::numeric from repro),
  1725.15::numeric,'reproduces the exact unallocated balance from the same-day compensation');
select is((select (p->>'unexplained_amount')::numeric from repro),1725.15::numeric,'quote exposes the actual unexplained amount');
select is((select (p->>'retained_amount')::numeric from repro),0::numeric,'unapproved amount cannot be relabelled as retained');
select is((select jsonb_array_length(p->'frozen_differences') from repro),1,'only the mismatched frozen right is flagged');
select is((select (p->'frozen_differences'->0->>'difference')::numeric from repro),1725.15::numeric,'the quote points to the exact frozen difference');
select is((select (p->>'confirmation_allowed')::boolean from repro),false,'UI receives a blocked preview with reason');
select throws_ok(
  $$select public.confirm_loan_profit_periods((select cycle_id from cases where name='reproduction'),
    '2026-12-05','repro-confirm-forbidden',(select p->>'preview_hash' from repro))$$,
  'P0001','El fondo de utilidades no concilia con el rendimiento EA, las asignaciones y las retenciones justificadas.',
  'even the correct hash cannot confirm a known discrepancy');
select is((select count(*) from public.loan_profit_period_distributions d join cases c on c.cycle_id=d.cycle_id
  where c.name='reproduction'),0::bigint,'blocked confirmation creates no distribution');
select is((select count(*) from public.member_settlements s join paid_before b on b.id=s.id where to_jsonb(s)=to_jsonb(b)),
  2::bigint,'both paid settlement records are unchanged');

-- Separate case recreates the exact interest reversal delta without copying legacy data.
select pg_temp.seed('history',2);
create temp table original as select pg_temp.interest('history','original','2026-10-10',52851) as id;
select public.phasea_reverse_base(id,'history-reversal','2026-10-16','Synthetic dated reversal') from original;
create temp table history_checks as
select dt::date as cut,
  (select coalesce(sum(sh.amount),0) from public.loan_profit_shares(c.cycle_id,dt::date) sh) as derived,
  (select coalesce(-sum(le.amount),0) from public.ledger_entries le
   join public.financial_operations fo on fo.id=le.operation_id
   where fo.cycle_id=c.cycle_id and le.account='member_loan_profit_fund' and fo.effective_date<=dt::date) as ledger
from generate_series('2026-10-09'::date,'2026-10-17'::date,'1 day') dt
cross join cases c where c.name='history';
select is((select ledger from history_checks where cut='2026-10-10'),47565.90::numeric,'fixture reproduces the historical amount at stake');
select is((select count(*) from history_checks where cut between '2026-10-10' and '2026-10-15' and derived=ledger and ledger=47565.90),
  6::bigint,'a future reversal has no effect at any of the six historical cuts');
select is((select derived from history_checks where cut='2026-10-16'),0::numeric,'a reversal applies starting on its own date');
select is((select derived from history_checks where cut='2026-10-09'),0::numeric,'the original recognition never appears before its own date');

-- Swapping which settlement is confirmed first cannot change the other quote's frozen basis.
-- Observe the actual settlement preview before and after a same-day confirmation in each direction.
select pg_temp.seed('forward',3,true);
select pg_temp.seed('backward',3,true);
create temp table order_quotes (direction text, phase text, quote jsonb);
do $$
declare
  scenario text; first_rank integer; second_rank integer; cm uuid; fixed_id uuid;
  c cases; p people; loan uuid; first_member uuid; quote jsonb;
begin
  foreach scenario in array array['forward','backward'] loop
    first_rank := case when scenario='forward' then 1 else 2 end;
    second_rank := 3-first_rank;
    select * into c from cases where cases.name=scenario;
    select cycle_member_id into first_member from people where case_name=scenario and rank=first_rank;
    select cycle_member_id into cm from people where case_name=scenario and rank=second_rank;
    select cycle_member_id into fixed_id from people where case_name=scenario and rank=4;
    perform public.register_savings_contribution(fixed_id,scenario||'-fixed-contrib',300000,'2026-09-21',2026,9,'cash','manual');
    perform public.create_b_operation(c.workspace_id,c.cycle_id,scenario||'-opening-cash','legacy_opening','2026-01-01',
      'cycles',c.cycle_id,'{}','[{"account":"cash","amount":200000,"liquidity_location":"cash"},{"account":"legacy_migration_equity","amount":-200000}]');
    perform pg_temp.interest(scenario,'earlier-interest','2026-09-01',100000.02);
    for p in select * from people where case_name=scenario and rank in (1,2) loop
      perform public.register_savings_contribution(p.cycle_member_id,scenario||'-saving-'||p.rank,300000,'2026-09-21',2026,9,'cash','manual');
      select id into loan from public.create_loan_contract(c.cycle_id,scenario||'-loan-'||p.rank,p.member_id,null,null,
        100000,'fixed_interest','MONTHLY_FIXED',0.25,3,'2026-10-01');
      perform public.set_loan_settlement_agreement(loan,'P013_FIRST_MONTH');
      perform public.confirm_loan_disbursement(loan,scenario||'-disbursement-'||p.rank,'2026-10-01');
    end loop;
    insert into order_quotes values(scenario,'before',public.preview_member_settlement(cm,'2026-10-21',0,0,0));
    quote := public.preview_member_settlement(first_member,'2026-10-21',0,0,0);
    perform public.confirm_member_settlement(first_member,scenario||'-first-settlement','2026-10-21',0,0,0,quote->>'preview_hash');
    quote := public.preview_member_settlement(cm,'2026-10-21',0,0,0);
    insert into order_quotes values(scenario,'after',quote);
    perform public.confirm_member_settlement(cm,scenario||'-second-settlement','2026-10-21',0,0,0,quote->>'preview_hash');
  end loop;
end $$;
select is((select count(*) from order_quotes a join order_quotes b using(direction) where a.phase='before' and b.phase='after'
    and a.quote->>'loan_profit_frozen'=b.quote->>'loan_profit_frozen'
    and a.quote->>'loan_profit_ea_charge'=b.quote->>'loan_profit_ea_charge'),
  2::bigint,'frozen utility and EA proration are order-independent in both directions');

-- An undisputed, balanced distribution is still confirmable with its exact hash and idempotent key.
select pg_temp.seed('balanced',3);
select pg_temp.interest('balanced','interest','2026-10-22',100000.01);
create temp table eligible as
select c.cycle_id,public.preview_loan_profit_periods(c.cycle_id,'2026-12-05') p from cases c where c.name='balanced';
select is((select (p->>'unexplained_amount')::numeric from eligible),0::numeric,'zero-cent variance on a balanced distribution');
select is((select sum((b->>'amount')::numeric) from eligible cross join lateral jsonb_array_elements(p->'beneficiaries') b),
  (select (p->>'fund_total')::numeric from eligible),'all beneficiary centavos sum exactly to the fund');
select throws_ok($$select public.confirm_loan_profit_periods(cycle_id,'2026-12-05','balanced-null',null) from eligible$$,
  'P0001','Los datos cambiaron desde el calculo. Vuelva a calcular.','confirmation requires an exact preview hash');
select lives_ok($$select public.confirm_loan_profit_periods(cycle_id,'2026-12-05','balanced-confirm',p->>'preview_hash') from eligible$$,
  'reconciled distribution can be confirmed');
select lives_ok($$select public.confirm_loan_profit_periods(cycle_id,'2026-12-05','balanced-confirm',p->>'preview_hash') from eligible$$,
  'same key and same verified hash replays the posted result');
select is((select count(*) from public.loan_profit_period_distributions d join eligible e on e.cycle_id=d.cycle_id),
  1::bigint,'idempotent confirmation does not duplicate disbursement obligations');
select is((select coalesce(sum(le.amount),0) from public.ledger_entries le join eligible e on e.cycle_id=le.cycle_id
  where le.account='member_loan_profit_fund'),0::numeric,'posting leaves exactly zero available if there is no approved retention');

-- A receipt with no eligible participant has an explicit destination. A later signed difference may not use it.
select pg_temp.seed('retained',2);
update public.cycle_members set participation_start_month=10
where cycle_id=(select cycle_id from cases where name='retained');
select pg_temp.interest('retained','before-members','2026-09-01',1000.01);
select pg_temp.interest('retained','with-members','2026-10-22',1000.02);
create temp table retention as
select c.cycle_id,public.preview_loan_profit_periods(c.cycle_id,'2026-12-05') p from cases c where c.name='retained';
select is((select (p->>'retained_amount')::numeric from retention),900.01::numeric,'interest earned without eligible members is explicitly retained');
select is((select p->>'retained_reason' from retention),'no_eligible_members_at_recognition','retention carries an accounting reason');
select lives_ok($$select public.confirm_loan_profit_periods(cycle_id,'2026-12-05','retained-confirm',p->>'preview_hash') from retention$$,
  'a justified retention still allows confirmation');
select is((select -sum(le.amount) from public.ledger_entries le join retention r on r.cycle_id=le.cycle_id
  where le.account='member_loan_profit_fund'),900.01::numeric,'only the explained retention remains in the ledger after confirming');

select pg_temp.seed('overallocated',2);
select pg_temp.interest('overallocated','recorded-interest','2026-09-01',1000);
select pg_temp.paid_freeze('overallocated',1,450.01,0);
create temp table overallocated as
select public.preview_loan_profit_periods(cycle_id,'2026-12-05') p from cases where name='overallocated';
select is((select (p->>'unexplained_amount')::numeric from overallocated),-0.01::numeric,'a one-cent excess is detected without tolerance');
select is((select (p->>'confirmation_allowed')::boolean from overallocated),false,'overallocations also block the preview');

select pg_temp.paid_freeze('overallocated',2,449.99,0);
create temp table cancelling_differences as
select public.preview_loan_profit_periods(cycle_id,'2026-12-05') p from cases where name='overallocated';
select is((select (p->>'unexplained_amount')::numeric from cancelling_differences),0::numeric,'opposite frozen differences can net to zero');
select is((select jsonb_array_length(p->'frozen_differences') from cancelling_differences),2,'offsetting differences preserve evidence for both members');
select is((select (p->>'confirmation_allowed')::boolean from cancelling_differences),false,'a net zero difference does not conceal individual discrepancies');

select * from finish();
rollback;
