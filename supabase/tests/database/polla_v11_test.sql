begin;
create extension if not exists pgtap;
select plan(37);

insert into auth.users(id, aud, role, email) values
  ('a1100000-0000-4000-8000-000000000001', 'authenticated', 'authenticated', 'v11-sql-admin@example.test'),
  ('a1100000-0000-4000-8000-000000000002', 'authenticated', 'authenticated', 'v11-sql-outsider@example.test');
insert into public.workspaces(id, name) values ('a1100000-0000-4000-8000-000000000003', 'Polla V11 SQL TEST');
insert into public.workspace_users values ('a1100000-0000-4000-8000-000000000003', 'a1100000-0000-4000-8000-000000000001', 'admin');
insert into public.cycles(id, workspace_id, year, name, starts_on, closes_on, status, settlement_rules_version) values
  ('a1100000-0000-4000-8000-000000000004', 'a1100000-0000-4000-8000-000000000003', 2026, 'Histórico sintético', '2026-01-01', '2026-12-31', 'active', 'fin03-2026'),
  ('a1100000-0000-4000-8000-000000000005', 'a1100000-0000-4000-8000-000000000003', 2027, 'Ciclo nuevo sintético', '2027-01-01', '2027-12-31', 'active', 'fin03-2026');
insert into public.members (id, workspace_id, display_name)
select ('a1100000-0000-4000-8000-0000000001' || lpad(i::text,2,'0'))::uuid, 'a1100000-0000-4000-8000-000000000003', 'Socio TEST ' || i
from generate_series(1,10) i;
insert into public.cycle_members (id, workspace_id, cycle_id, member_id, monthly_quota, participates_in_polla)
select ('a1100000-0000-4000-8000-0000000002' || lpad(i::text,2,'0'))::uuid, workspace_id,
  'a1100000-0000-4000-8000-000000000004', id, 150000, true
from public.members m cross join lateral (select right(m.id::text,2)::integer as i) n
where workspace_id = 'a1100000-0000-4000-8000-000000000003';
insert into public.cycle_members (id, workspace_id, cycle_id, member_id, monthly_quota, participates_in_polla, savings_status)
select ('a1100000-0000-4000-8000-0000000003' || lpad(i::text,2,'0'))::uuid, workspace_id,
  'a1100000-0000-4000-8000-000000000005', id, 150000, i <> 2, case when i = 3 then 'withdrawn' else 'active' end
from public.members m cross join lateral (select right(m.id::text,2)::integer as i) n
where workspace_id = 'a1100000-0000-4000-8000-000000000003';

set local natillera.civil_today = '2027-03-01';
set local request.jwt.claim.sub = 'a1100000-0000-4000-8000-000000000001';
do $$ declare a public.polla_activities; op public.financial_operations; rights jsonb; preview jsonb; mm integer; item record; n integer;
begin
  foreach mm in array array[1,3,6] loop
    a := public.create_polla_activity('a1100000-0000-4000-8000-000000000004', 2026, mm, 'Fuente TEST ' || mm);
    op := public.create_b_operation(a.workspace_id,a.cycle_id,'v11-collective-' || mm,'polla_contribution',make_date(2026,mm,5),
      'polla_activities',a.id,'{}',jsonb_build_array(jsonb_build_object('account','cash','amount',100000),
      jsonb_build_object('account','polla_pool','amount',-100000,'polla_activity_id',a.id)));
    insert into public.polla_contributions(id,workspace_id,cycle_id,activity_id,operation_id,idempotency_key,amount,paid_date,legacy_collective,legacy_id)
    values (op.id,a.workspace_id,a.cycle_id,a.id,op.id,op.id::text,100000,make_date(2026,mm,5),true,'v11-source-' || mm);
    if mm = 6 then
      select jsonb_agg(jsonb_build_object('cycle_member_id',cm.id,'contribution_id',op.id,'amount',10000,
        'eligible_on','2026-06-05','evidence','Evidencia individual sintética para TEST')) into rights
      from public.cycle_members cm where cm.cycle_id=a.cycle_id;
      preview := public.preview_polla_historical_rights(a.id, rights);
      perform public.confirm_polla_historical_rights(a.id,rights,preview->>'preview_hash','v11-june-v10');
      perform public.award_polla_prize_to_capital(a.id,'a1100000-0000-4000-8000-000000000201','v11-existing-june',50000,'2026-06-10');
    else
      for n in 1..2 loop
        select case when mm = 1 and n = 2 then 40000 else 50000 end as gross,
          ('a1100000-0000-4000-8000-00000000020' || n)::uuid as winner into item;
        op := public.create_b_operation(a.workspace_id,a.cycle_id,'v11-import-' || mm || '-' || n,'polla_prize_awarded',make_date(2026,mm,10),
          'polla_activities',a.id,'{}',jsonb_build_array(jsonb_build_object('account','polla_pool','amount',item.gross,'polla_activity_id',a.id),
          jsonb_build_object('account','admin_payable','amount',-5000),jsonb_build_object('account','prizes_payable','amount',5000-item.gross)));
        insert into public.polla_prizes(workspace_id,cycle_id,activity_id,winner_cycle_member_id,award_operation_id,
          idempotency_key,gross_amount,admin_commission,net_amount,legacy_id,legacy_game,legacy_payment_status)
          values (a.workspace_id,a.cycle_id,a.id,item.winner,op.id,op.id::text,item.gross,5000,item.gross-5000,
            'v11-legacy-' || mm || '-' || n,'Juego histórico TEST','historical_payment_unverified');
      end loop;
    end if;
  end loop;
  perform public.create_b_operation('a1100000-0000-4000-8000-000000000003','a1100000-0000-4000-8000-000000000004',
    'v11-unassigned','polla_contribution','2026-01-05',null,null,'{}',
    '[{"account":"cash","amount":570000},{"account":"polla_pool","amount":-570000}]');
end $$;

set local role authenticated;
create temporary view v11_budget as select jsonb_array_elements(public.polla_monthly_reconciliation('a1100000-0000-4000-8000-000000000004')->'months') as month;
select is((select (month->>'available')::numeric from v11_budget where month->>'period_month'='6'), 50000::numeric, 'Junio conserva disponible de 50000');
select is((public.polla_monthly_reconciliation('a1100000-0000-4000-8000-000000000004')->>'global_pool')::numeric, 630000::numeric, 'Bolsa global sintética sin ajustes');
select is((public.polla_monthly_reconciliation('a1100000-0000-4000-8000-000000000004')->>'unassigned_pool')::numeric, 570000::numeric, 'Diferencia global desglosada como saldo sin período');
select is((select array_agg((month->>'consumed')::numeric order by month->>'period_month') from v11_budget),array[90000,100000,50000]::numeric[],'Enero, marzo y junio mantienen su consumo bruto');
select is((select count(*) from public.polla_games where played_on is null), 4::bigint, 'Cuatro juegos importados conservan fechas desconocidas');
select is((select count(*) from public.polla_historical_rights), 10::bigint, 'V10 conserva los diez derechos y su fuente');
select throws_ok($$select public.register_polla_game((select id from public.polla_activities where period_month=6),'a1100000-0000-4000-8000-000000000202','v11-date-too-early',50000,'2026-06-04','Sorteo')$$,
  'P0001',null,'El pago posterior no habilita un premio a una fecha anterior');
create temporary view v11_june_args as select id from public.polla_activities where period_month=6;
select lives_ok($$select public.register_polla_game((select id from v11_june_args),'a1100000-0000-4000-8000-000000000202','v11-second-june',50000,'2026-06-20','Fútbol')$$, 'Junio admite un segundo juego de 50000');
select is((select (month->>'available')::numeric from v11_budget where month->>'period_month'='6'), 0::numeric, 'Junio agotado');
select is((select count(distinct game_id) from public.polla_prizes where activity_id=(select id from v11_june_args)),2::bigint,'Los dos premios corresponden a juegos distintos');
reset role;
select throws_ok($$insert into public.polla_prizes(workspace_id,cycle_id,activity_id,game_id,winner_cycle_member_id,award_operation_id,
  idempotency_key,gross_amount,admin_commission,net_amount,awarded_at)
  select workspace_id,cycle_id,activity_id,game_id,winner_cycle_member_id,award_operation_id,
    'v11-duplicate-game',gross_amount,admin_commission,net_amount,awarded_at
  from public.polla_prizes where idempotency_key='v11-second-june'$$,'23505',null,'Restricción impide dos premios vigentes en un mismo juego');
set local role authenticated;
select is((select sum(amount) from public.member_capital_credits where cycle_member_id='a1100000-0000-4000-8000-000000000202'),45000::numeric,'Neto acreditado sin debitar la bolsa otra vez');
select lives_ok($$select public.register_polla_game((select id from v11_june_args),'a1100000-0000-4000-8000-000000000202','v11-second-june',50000,'2026-06-20','Fútbol')$$,'Reintento exacto aun con mes agotado');
select throws_ok($$select public.register_polla_game((select id from v11_june_args),'a1100000-0000-4000-8000-000000000202','v11-second-june',50000,'2026-06-20','Lotería')$$,'P0001',null,'Clave repetida con tipo distinto se rechaza');
select throws_ok($$select public.register_polla_game((select id from v11_june_args),'a1100000-0000-4000-8000-000000000203','v11-third-june',5000,'2026-06-20','Tercero')$$,'P0001',null,'Un tercer premio se rechaza aunque sobre dinero en la bolsa global');
select public.reverse_polla_prize((select id from public.polla_prizes where idempotency_key='v11-second-june'),'v11-reverse-june','2026-06-21','Corrección sintética');
select is((select (month->>'available')::numeric from v11_budget where month->>'period_month'='6'),50000::numeric,'Reverso restituye el bruto');
select is((select count(*) from public.polla_games where activity_id=(select id from v11_june_args)),2::bigint,'Reverso conserva el juego auditado');

create temporary view v11_receipt as select id from public.financial_operations where idempotency_key='v11-combined';
select lives_ok($$select public.register_monthly_member_receipt('a1100000-0000-4000-8000-000000000301',2,'2027-01-15',160000,'automatic','cash',null,150000,10000,'v11-combined')$$,'Pago combinado anticipado en 2027');
select is((select array_agg(amount order by account) from public.ledger_entries where operation_id=(select id from v11_receipt)),
  array[160000,-10000,-150000]::numeric[], 'Una entrada de caja y dos asignaciones exactas');
select lives_ok($$select public.register_monthly_member_receipt('a1100000-0000-4000-8000-000000000301',2,'2027-01-15',160000,'automatic','cash',null,150000,10000,'v11-combined')$$,'Reintento exacto conserva la recepción');
select throws_ok($$select public.register_monthly_member_receipt('a1100000-0000-4000-8000-000000000301',2,'2027-01-15',160000,'automatic','cash',null,150000,10000,'v11-duplicate-other-key')$$,'P0001',null,'Otro intento no vuelve a completar un mes pagado');
select is((public.preview_monthly_member_receipt('a1100000-0000-4000-8000-000000000302',2,'2027-01-15',160000,'automatic')->>'unallocated')::numeric,10000::numeric,'Socio que solo ahorra conserva el excedente sin asignar');
select throws_ok($$select public.preview_monthly_member_receipt('a1100000-0000-4000-8000-000000000303',2,'2027-01-15',10000,'polla')$$,'P0001',null,'Un socio retirado no adquiere obligaciones nuevas');
select public.reverse_financial_operation((select id from v11_receipt),'v11-reverse-receipt','2027-01-16','Reverso sintético');
select ok(exists(select 1 from public.savings_contributions where receipt_operation_id=(select id from v11_receipt) and status='reversed')
  and exists(select 1 from public.polla_contributions where operation_id=(select id from v11_receipt) and status='reversed'), 'Reverso sincroniza las dos asignaciones');
select is((select count(*) from public.polla_participants where cycle_id='a1100000-0000-4000-8000-000000000005'),0::bigint,'Pago revertido deja de conferir participación operativa');
select lives_ok($$select public.register_monthly_member_receipt('a1100000-0000-4000-8000-000000000301',2,'2027-01-17',4000,'polla','cash',null,0,4000,'v11-partial-polla')$$,'Admite un pago separado y parcial de Polla');
select is(jsonb_array_length(public.polla_game_options('a1100000-0000-4000-8000-000000000005',2,'2027-01-17')->'winner_ids'),0,'Pago parcial no se convierte en derecho');
select lives_ok($$select public.register_monthly_member_receipt('a1100000-0000-4000-8000-000000000301',2,'2027-01-17',6000,'polla','cash',null,0,6000,'v11-complete-polla')$$,'Otro pago completa la cuota del mes');
select is(jsonb_array_length(public.polla_game_options('a1100000-0000-4000-8000-000000000005',2,'2027-01-17')->'winner_ids'),1,'Dos pagos válidos confieren un solo derecho');
select is((public.link_existing_savings_contribution_to_ledger((select id from public.savings_contributions where receipt_operation_id=(select id from v11_receipt)))).id,
  (select id from v11_receipt),'El enlace histórico de ahorro devuelve el recibo sin duplicar caja');
select public.create_bank_account('a1100000-0000-4000-8000-000000000005','Banco de recibos TEST','TEST','');
select lives_ok($$select public.register_monthly_member_receipt('a1100000-0000-4000-8000-000000000302',2,'2027-01-17',45000,
  'savings','bank_transfer',(select id from public.bank_accounts where display_name='Banco de recibos TEST'),45000,0,'v11-savings-bank')$$,
  'Un socio sin Polla puede recibir ahorro parcial por banco');
select is((select l.amount from public.ledger_entries l join public.financial_operations o on o.id=l.operation_id
  where o.idempotency_key='v11-savings-bank' and l.account='cash' and l.liquidity_location='bank'
  and l.bank_account_id=(select id from public.bank_accounts where display_name='Banco de recibos TEST')),45000::numeric,'La entrada de caja llega a la cuenta receptora');
select throws_ok($$select public.register_monthly_member_receipt('a1100000-0000-4000-8000-000000000301',3,'2027-01-17',160000,
  'automatic','cash',null,149000,11000,'v11-outdated-receipt')$$,'P0001',null,'El registro rechaza una distribución desactualizada');
select ok(not has_table_privilege('authenticated','public.polla_games','INSERT, UPDATE, DELETE'),'Escritura de juegos reservada a las RPC');
select is((select count(*) from (select operation_id from public.ledger_entries group by operation_id having sum(amount)<>0) b),0::bigint,'El ledger permanece balanceado');
set local request.jwt.claim.sub = 'a1100000-0000-4000-8000-000000000002';
select is((select count(*) from public.polla_games),0::bigint,'RLS niega juegos al usuario ajeno');
select throws_ok($$select public.polla_game_options('a1100000-0000-4000-8000-000000000004',6,'2026-06-20')$$,'P0001',null,'Los derechos también están protegidos en la RPC');
select * from finish();
rollback;
