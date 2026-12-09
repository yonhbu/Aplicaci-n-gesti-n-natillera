-- Approved inclusive withdrawal date. This migration only installs definitions.
-- An allocation's existing amount is the total payable. Immutable distribution
-- snapshots and ledger payloads retain each component and its source identifiers.

create or replace function public.loan_profit_shares_at(p_cycle_id uuid, p_cut_date date, p_freezing boolean)
returns table (operation_id uuid, effective_date date, cycle_member_id uuid, member_id uuid, amount numeric, kind text)
language plpgsql
stable
set search_path = ''
as $$
#variable_conflict use_column
declare
  op record;
  reserved numeric(18,2) := 0;
  need numeric(18,2);
  take numeric(18,2);
  coll_cents numeric;
begin
  for op in
    select fo.id as op_id, fo.effective_date as op_date, round(-sum(le.amount), 2) as fund, fo.operation_type
    from public.financial_operations fo
    join public.ledger_entries le on le.operation_id = fo.id and le.account = 'member_loan_profit_fund'
    left join public.member_settlements origin on origin.operation_id = fo.id and origin.cycle_id = fo.cycle_id
    where fo.cycle_id = p_cycle_id
      and fo.effective_date <= p_cut_date
      and fo.operation_type in ('loan_payment', 'loan_prepayment', 'member_settlement_confirmed', 'legacy_loan_interest_correction')
      -- The freeze uses the same basis for all withdrawals on this civil date.
      and not (p_freezing and fo.operation_type = 'member_settlement_confirmed' and fo.effective_date = p_cut_date)
      and not exists (
        select 1 from public.financial_operations rev
        where rev.reverses_operation_id = fo.id and rev.effective_date <= p_cut_date
      )
    group by fo.id, fo.effective_date, origin.cycle_member_id
    having -sum(le.amount) > 0
    -- The civil date governs eligibility. Process ordinary receipts first and order
    -- same-day offsets by the member, so confirmations in reverse order yield the same cents.
    order by fo.effective_date, (fo.operation_type = 'member_settlement_confirmed'), origin.cycle_member_id, fo.id
  loop
    -- FIN-06: el 12 % EA ya cubierto por retirados (descontado de su parte congelada) cuenta como reservado.
    need := greatest(0, public.fin_ea_accrued(p_cycle_id, op.op_date) - reserved - coalesce((
      select sum(coalesce((s.snapshot->>'loan_profit_ea_charge')::numeric, 0)) from public.loan_profit_settlements_at(p_cycle_id, p_cut_date) s
      where s.cut_date < op.op_date
         -- Prospective freezes share one EA reserve. Net that charge before
         -- distributing a same-day offset; legacy paid snapshots keep their recorded basis.
         or (s.cut_date = op.op_date and op.operation_type = 'member_settlement_confirmed'
             and s.snapshot->>'loan_profit_freeze_basis' = 'fin05-civil-day-undisputed-v2')
    ), 0));
    take := least(op.fund, need);
    reserved := reserved + take;
    if take > 0 then
      operation_id := op.op_id; effective_date := op.op_date; cycle_member_id := null; member_id := null; amount := take; kind := 'ea_reserve';
      return next;
    end if;
    coll_cents := round((op.fund - take) * 100);
    if coll_cents > 0 then
      return query
      with el as (
        select cm.id as cmid, cm.member_id as mid,
               row_number() over (order by m.display_name, cm.id) as rn,
               count(*) over () as n
        from public.cycle_members cm
        join public.members m on m.id = cm.member_id
        where cm.cycle_id = p_cycle_id
          and cm.economic_mode = 'collective'
          and cm.participates_in_loan_profit
          and cm.participation_start_month <= extract(month from op.op_date)::integer
          and not exists (
            select 1 from public.loan_profit_settlements_at(p_cycle_id, p_cut_date) s
            where s.cycle_member_id = cm.id and s.cut_date < op.op_date
          )
          and (cm.savings_status = 'active' or exists (
            select 1 from public.member_settlements s2
            where s2.cycle_member_id = cm.id and (s2.status <> 'reversed' or exists (
              select 1 from public.loan_profit_settlements_at(p_cycle_id, p_cut_date) history
              where history.id = s2.id
            ))
          ))
      )
      select op.op_id, op.op_date, el.cmid, el.mid,
             round((floor(coll_cents / el.n) + case when el.rn <= coll_cents - floor(coll_cents / el.n) * el.n then 1 else 0 end) / 100.0, 2),
             'collective'::text
      from el;
      if not found then
        operation_id := op.op_id; effective_date := op.op_date; cycle_member_id := null; member_id := null; amount := round(coll_cents / 100.0, 2); kind := 'no_beneficiary';
        return next;
      end if;
    end if;
  end loop;
end;
$$;

-- Record the prospective freeze basis without updating any saved settlement.
do $migration$
declare
  definition text;
begin
  select pg_get_functiondef('public.completion_preview_base(uuid,date,numeric,numeric,numeric)'::regprocedure) into definition;
  if strpos(definition, '''fin05-civil-day-undisputed-v1''') = 0 then
    raise exception 'No se encontró la versión esperada de la base congelada.';
  end if;
  execute replace(definition, '''fin05-civil-day-undisputed-v1''', '''fin05-civil-day-undisputed-v2''');
end;
$migration$;

create or replace function public.preview_loan_profit_periods(p_cycle_id uuid, p_cut_date date)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  target_cycle public.cycles%rowtype;
  fund_total numeric(18,2);
  ea_reserved numeric(18,2);
  ea_total numeric(18,2);
  deficit numeric(18,2);
  no_beneficiary numeric(18,2);
  frozen_total numeric(18,2);
  active_pool numeric(18,2);
  shortfall numeric(18,2);
  admin_available numeric(18,2);
  admin_cover numeric(18,2);
  remaining numeric(18,2);
  unverified_sources numeric(18,2);
  unresolved integer;
  ledger_fund numeric(18,2);
  collective_total numeric(18,2);
  unexplained numeric(18,2);
  ledger_difference numeric(18,2);
  frozen_differences jsonb;
  complement_total numeric(18,2);
  old_distributions integer;
  beneficiaries jsonb;
  snapshot jsonb;
begin
  if auth.uid() is null then raise exception 'Debe iniciar sesion.'; end if;
  select * into target_cycle from public.cycles where id = p_cycle_id;
  if target_cycle.id is null then raise exception 'Ciclo no encontrado.'; end if;
  if not public.current_user_is_workspace_admin(target_cycle.workspace_id) then raise exception 'No tiene permiso sobre este workspace.'; end if;
  if p_cut_date is null or p_cut_date in ('infinity'::date, '-infinity'::date) then raise exception 'Fecha de corte invalida.'; end if;

  create temporary table if not exists fin05_shares (operation_id uuid, effective_date date, cycle_member_id uuid, member_id uuid, amount numeric, kind text) on commit drop;
  delete from pg_temp.fin05_shares where true;
  insert into pg_temp.fin05_shares select * from public.loan_profit_shares(p_cycle_id, p_cut_date);

  select round(coalesce(sum(amount), 0), 2) into fund_total from pg_temp.fin05_shares;
  select round(coalesce(sum(amount) filter (where kind = 'ea_reserve'), 0), 2),
         round(coalesce(sum(amount) filter (where kind = 'no_beneficiary'), 0), 2)
  into ea_reserved, no_beneficiary from pg_temp.fin05_shares;
  ea_total := public.fin_ea_accrued(p_cycle_id, p_cut_date);
  -- FIN-06: descontar el 12 % EA que ya cubrieron los retirados con su parte congelada.
  deficit := greatest(0, ea_total - ea_reserved - coalesce((
    select sum(coalesce((s.snapshot->>'loan_profit_ea_charge')::numeric, 0)) from public.loan_profit_settlements_at(p_cycle_id, p_cut_date) s
    where s.cut_date < target_cycle.closes_on
  ), 0));

  create temporary table if not exists fin05_retirement_members_v2 (cycle_member_id uuid, member_id uuid, display_name text, share numeric(18,2), frozen boolean, frozen_amount numeric(18,2), unresolved boolean, final_amount numeric(18,2), settlement_id uuid, ea_charge numeric(18,2), withdrawal_date date, complement numeric(18,2), complement_sources jsonb) on commit drop;
  delete from pg_temp.fin05_retirement_members_v2 where true;
  insert into pg_temp.fin05_retirement_members_v2
  select cm.id, cm.member_id, m.display_name,
         round(coalesce((select sum(sh.amount) from pg_temp.fin05_shares sh where sh.cycle_member_id = cm.id and sh.kind = 'collective'), 0), 2),
         st.id is not null and st.cut_date < target_cycle.closes_on,
         case when st.id is not null and st.cut_date < target_cycle.closes_on then coalesce((st.snapshot->>'loan_profit_frozen')::numeric, null) end,
         st.id is not null and st.cut_date < target_cycle.closes_on and not (st.snapshot ? 'loan_profit_frozen'),
         0, st.id, coalesce((st.snapshot->>'loan_profit_ea_charge')::numeric, 0), st.cut_date, 0, '[]'::jsonb
  from public.cycle_members cm
  join public.members m on m.id = cm.member_id
  left join lateral (
    select ms.id, ms.cut_date, ms.snapshot from public.loan_profit_settlements_at(p_cycle_id, p_cut_date) ms
    where ms.cycle_member_id = cm.id order by ms.cut_date, ms.id limit 1
  ) st on true
  where cm.cycle_id = p_cycle_id and cm.economic_mode = 'collective' and cm.participates_in_loan_profit;

  update pg_temp.fin05_retirement_members_v2 set final_amount = coalesce(frozen_amount, share) where frozen;
  select round(coalesce(sum(final_amount) filter (where frozen), 0), 2), round(coalesce(sum(share) filter (where not frozen), 0), 2)
  into frozen_total, active_pool from pg_temp.fin05_retirement_members_v2;
  shortfall := greatest(0, deficit - active_pool);
  -- FIN-07: el faltante del 12 % EA lo cubre el administrador con su fondo acumulado (comisiones, multas, 10 % de intereses).
  select round(-coalesce(sum(le.amount), 0), 2) into admin_available
  from public.ledger_entries le join public.financial_operations fo on fo.id = le.operation_id
  where fo.cycle_id = p_cycle_id and le.account = 'admin_payable' and fo.effective_date <= p_cut_date;
  admin_cover := least(shortfall, greatest(0, admin_available));
  remaining := shortfall - admin_cover;
  -- Creditos al fondo de socios que no vienen de cobros verificables: se informan y no se reparten.
  select round(coalesce(-sum(le.amount), 0), 2) into unverified_sources
  from public.ledger_entries le join public.financial_operations fo on fo.id = le.operation_id
  where fo.cycle_id = p_cycle_id and le.account = 'member_loan_profit_fund' and le.amount < 0 and fo.effective_date <= p_cut_date
    and fo.operation_type not in ('loan_payment', 'loan_prepayment', 'member_settlement_confirmed', 'legacy_loan_interest_correction')
    and not exists (select 1 from public.financial_operations rev where rev.reverses_operation_id = fo.id and rev.effective_date <= p_cut_date)
    -- A coordinated reversal restores the original fund; it is not new income.
    -- Exclude only the reversal actually linked to a reversed distribution.
    and not (fo.operation_type = 'loan_profit_period_reversed' and exists (
      select 1 from public.loan_profit_period_distributions d
      where d.reversed_operation_id = fo.id and d.status = 'reversed'
        and d.cycle_id = p_cycle_id
    ));

  -- Descuento a prorrata del 12 % EA devengado despues del ultimo cobro, solo sobre socios activos.
  with base as (
    select cycle_member_id, display_name, round(share * 100) as sc,
           row_number() over (order by display_name, cycle_member_id) as rn
    from pg_temp.fin05_retirement_members_v2 where not frozen
  ), target as (
    select greatest(0, round(active_pool * 100) - round(least(deficit, active_pool) * 100)) as tc, nullif(round(active_pool * 100), 0) as pc
  ), alloc as (
    select b.cycle_member_id, b.rn, floor(b.sc * t.tc / t.pc) as cents, t.tc from base b cross join target t where t.pc is not null
  ), rem as (
    select a.*, a.tc - sum(a.cents) over () as remainder from alloc a
  )
  update pg_temp.fin05_retirement_members_v2 fm set final_amount = round((r.cents + case when r.rn <= r.remainder then 1 else 0 end) / 100.0, 2)
  from rem r where fm.cycle_member_id = r.cycle_member_id;

  -- A positive delta is established only when the same-day shares fully explain it.
  -- A legacy freeze may already include the interest. Never credit it a second time.
  with proven_origins as (
    select o.id, o.effective_date, s.id as settlement_id, s.cycle_member_id,
      coalesce((s.snapshot->>'loan_interest_due')::numeric,
        (s.snapshot->>'p013_first_month_interest')::numeric, 0) as interest,
      -sum(le.amount) as fund
    from public.loan_profit_settlements_at(p_cycle_id, p_cut_date) s
    join public.financial_operations o on o.id = s.operation_id and o.cycle_id = s.cycle_id
      and o.reference_table = 'member_settlements' and o.reference_id = s.id
      and o.operation_type = 'member_settlement_confirmed' and o.effective_date = s.cut_date
    join public.ledger_entries le on le.operation_id = o.id and le.account = 'member_loan_profit_fund'
    group by o.id, s.id, s.cycle_member_id, s.snapshot
  ), eligible_complements as (
    select fm.cycle_member_id, sum(sh.amount) as amount,
      jsonb_agg(jsonb_build_object('operation_id', o.id, 'source_settlement_id', o.settlement_id,
        'source_cycle_member_id', o.cycle_member_id, 'effective_date', o.effective_date, 'amount', sh.amount)
        order by o.cycle_member_id, o.id) as sources
    from pg_temp.fin05_retirement_members_v2 fm
    join pg_temp.fin05_shares sh on sh.cycle_member_id = fm.cycle_member_id and sh.kind = 'collective'
      and sh.effective_date = fm.withdrawal_date
    join proven_origins o on o.id = sh.operation_id and o.interest > 0
      and o.fund = o.interest - round(o.interest * 0.10, 2)
    where fm.frozen and not fm.unresolved and sh.amount > 0
    group by fm.cycle_member_id
  )
  update pg_temp.fin05_retirement_members_v2 fm
  set complement = c.amount, complement_sources = c.sources, final_amount = fm.final_amount + c.amount
  from eligible_complements c
  where fm.cycle_member_id = c.cycle_member_id and fm.share - fm.final_amount - fm.ea_charge = c.amount;

  select coalesce(sum(fm.complement), 0) into complement_total from pg_temp.fin05_retirement_members_v2 fm;
  select count(*) filter (where fm.unresolved) into unresolved from pg_temp.fin05_retirement_members_v2 as fm;
  select count(*) into old_distributions from public.loan_profit_distributions d where d.cycle_id = p_cycle_id and d.status <> 'reversed';

  select coalesce(jsonb_agg(jsonb_build_object('cycle_member_id', cycle_member_id, 'member_id', member_id, 'display_name', display_name,
            'share', share, 'amount', final_amount, 'frozen_at_withdrawal', frozen,
            'frozen_original_amount', case when frozen then final_amount - complement end,
            'withdrawal_settlement_id', case when frozen then settlement_id end,
            'withdrawal_complement', complement, 'withdrawal_complement_sources', complement_sources) order by display_name, cycle_member_id), '[]'::jsonb)
  into beneficiaries from pg_temp.fin05_retirement_members_v2;

  select coalesce(sum(fm.final_amount), 0) into collective_total from pg_temp.fin05_retirement_members_v2 fm;
  select coalesce(-sum(le.amount), 0) into ledger_fund
  from public.ledger_entries le
  join public.financial_operations fo on fo.id = le.operation_id
  where fo.cycle_id = p_cycle_id and fo.effective_date <= p_cut_date and le.account = 'member_loan_profit_fund';

  ledger_difference := ledger_fund - fund_total;
  unexplained := ledger_fund + admin_cover - ea_total - collective_total - no_beneficiary;
  select coalesce(jsonb_agg(jsonb_build_object(
    'settlement_id', fm.settlement_id, 'cycle_member_id', fm.cycle_member_id,
    'calculated_share', fm.share, 'frozen_amount', fm.final_amount - fm.complement,
    'ea_charge', fm.ea_charge, 'difference', fm.share - fm.final_amount - fm.ea_charge
  ) order by fm.cycle_member_id), '[]'::jsonb) into frozen_differences
  from pg_temp.fin05_retirement_members_v2 fm
  where fm.frozen and not fm.unresolved and fm.share <> fm.final_amount + fm.ea_charge;

  snapshot := jsonb_build_object(
    'rule_version', 'fin05-loan-profit-civil-withdrawal-v2',
    'withdrawal_complement_total', complement_total,
    'cycle_id', p_cycle_id,
    'cut_date', p_cut_date,
    'fund_total', fund_total,
    'ledger_fund', ledger_fund,
    'ledger_fund_difference', ledger_difference,
    'unexplained_amount', unexplained,
    'frozen_differences', frozen_differences,
    'retained_amount', no_beneficiary,
    'retained_reason', case when no_beneficiary > 0 then 'no_eligible_members_at_recognition' end,
    'ea_obligation', ea_total,
    'ea_reserved_chronological', ea_reserved,
    'ea_after_last_collection', deficit,
    'shortfall', shortfall,
    'admin_available', admin_available,
    'admin_cover', admin_cover,
    'remaining_shortfall', remaining,
    'unverified_fund_sources', unverified_sources,
    'undistributed_kept_in_fund', no_beneficiary,
    'no_beneficiary', no_beneficiary,
    'frozen_total', frozen_total,
    'active_total', round(coalesce((select sum(final_amount) from pg_temp.fin05_retirement_members_v2 where not frozen), 0), 2),
    'collective_total', collective_total,
    'unresolved_settlements', unresolved,
    'previous_distributions', old_distributions,
    'beneficiaries', beneficiaries,
    'confirmation_allowed', remaining = 0 and unverified_sources = 0 and unresolved = 0 and old_distributions = 0
      and ledger_difference = 0 and unexplained = 0 and frozen_differences = '[]'::jsonb
      and not exists (select 1 from public.loan_profit_period_distributions d where d.cycle_id = p_cycle_id and d.status <> 'reversed')
  );
  return snapshot || jsonb_build_object('preview_hash', md5(snapshot::text));
end;
$$;

create or replace function public.confirm_loan_profit_periods(p_cycle_id uuid, p_cut_date date, p_idempotency_key text, p_preview_hash text)
returns public.loan_profit_period_distributions
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  target_cycle public.cycles%rowtype;
  existing public.loan_profit_period_distributions%rowtype;
  created public.loan_profit_period_distributions%rowtype;
  preview jsonb;
  b jsonb;
  entries jsonb;
  collective numeric(18,2);
  base_amount numeric(18,2);
  complement numeric(18,2);
  ea numeric(18,2);
  op public.financial_operations%rowtype;
  cover numeric(18,2);
begin
  if auth.uid() is null then raise exception 'Debe iniciar sesion.'; end if;
  select * into target_cycle from public.cycles where id = p_cycle_id for update;
  if target_cycle.id is null then raise exception 'Ciclo no encontrado.'; end if;
  if not public.current_user_is_workspace_admin(target_cycle.workspace_id) then raise exception 'No tiene permiso sobre este workspace.'; end if;
  if nullif(trim(coalesce(p_idempotency_key, '')), '') is null then raise exception 'Falta la clave de idempotencia.'; end if;
  select * into existing from public.loan_profit_period_distributions where workspace_id = target_cycle.workspace_id and idempotency_key = trim(p_idempotency_key);
  if existing.id is not null then
    if existing.cycle_id = p_cycle_id and existing.preview_hash = p_preview_hash then return existing; end if;
    raise exception 'La clave de idempotencia del reparto ya existe con otro contenido.';
  end if;
  if target_cycle.settlement_rules_version is distinct from 'fin03-2026' then raise exception 'Active primero las reglas financieras 2026 del ciclo.'; end if;
  if p_cut_date <> target_cycle.closes_on then raise exception 'La utilidad de prestamos se reparte con corte en el cierre (%).', target_cycle.closes_on; end if;
  if public.fin_civil_today() < target_cycle.closes_on then raise exception 'Todavia no es la fecha de cierre (%).', target_cycle.closes_on; end if;

  preview := public.preview_loan_profit_periods(p_cycle_id, p_cut_date);
  if preview->>'preview_hash' is distinct from p_preview_hash then raise exception 'Los datos cambiaron desde el calculo. Vuelva a calcular.'; end if;
  if (preview->>'unexplained_amount')::numeric <> 0
     or (preview->>'ledger_fund_difference')::numeric <> 0
     or jsonb_array_length(preview->'frozen_differences') > 0 then
    raise exception 'El fondo de utilidades no concilia con el rendimiento EA, las asignaciones y las retenciones justificadas.';
  end if;
  if not (preview->>'confirmation_allowed')::boolean then
    raise exception 'No se puede confirmar: el 12 %% EA no alcanza ni con el fondo del administrador, hay creditos al fondo sin cobro verificable, liquidaciones sin derecho congelado o ya existe un reparto.';
  end if;
  collective := (preview->>'collective_total')::numeric;
  ea := (preview->>'ea_obligation')::numeric;
  cover := coalesce((preview->>'admin_cover')::numeric, 0);

  insert into public.loan_profit_period_distributions (workspace_id, cycle_id, idempotency_key, cut_date, preview_hash, snapshot, fund_total, ea_obligation, collective_total, created_by)
  values (target_cycle.workspace_id, p_cycle_id, trim(p_idempotency_key), p_cut_date, p_preview_hash, preview, (preview->>'fund_total')::numeric, ea, collective, auth.uid())
  returning * into created;

  -- El fondo de socios cubre el 12 % EA (contra savings_yield_expense) y el resto queda por pagar a cada socio A.
  entries := jsonb_build_array(jsonb_build_object('account', 'member_loan_profit_fund', 'amount', collective + ea - cover));
  if cover > 0 then
    entries := entries || jsonb_build_array(jsonb_build_object('account', 'admin_payable', 'amount', cover));
  end if;
  if ea > 0 then
    entries := entries || jsonb_build_array(jsonb_build_object('account', 'savings_yield_expense', 'amount', -ea));
  end if;
  for b in select * from jsonb_array_elements(preview->'beneficiaries') loop
    complement := (b->>'withdrawal_complement')::numeric;
    base_amount := (b->>'amount')::numeric - complement;
    if base_amount > 0 then
      entries := entries || jsonb_build_array(jsonb_build_object('account', 'utility_distribution_payable',
        'amount', -base_amount, 'member_id', (b->>'member_id')::uuid));
    end if;
    if complement > 0 then
      entries := entries || jsonb_build_array(jsonb_build_object('account', 'utility_distribution_payable',
        'amount', -complement, 'member_id', (b->>'member_id')::uuid));
    end if;
  end loop;
  op := public.create_b_operation(
    target_cycle.workspace_id, p_cycle_id, p_idempotency_key, 'loan_profit_period_confirmed', p_cut_date,
    'loan_profit_period_distributions', created.id,
    jsonb_build_object('distribution_id', created.id, 'collective_total', collective, 'ea_obligation', ea, 'admin_cover', cover,
      'retained_amount', preview->'retained_amount', 'retained_reason', preview->'retained_reason',
      'rule_version', preview->'rule_version', 'preview_hash', p_preview_hash,
      'withdrawal_complement_total', preview->'withdrawal_complement_total',
      'withdrawal_complements', coalesce((select jsonb_agg(b.item order by b.item->>'cycle_member_id')
        from jsonb_array_elements(preview->'beneficiaries') b(item) where (b.item->>'withdrawal_complement')::numeric > 0), '[]'::jsonb)),
    entries
  );
  update public.loan_profit_period_distributions set operation_id = op.id where id = created.id returning * into created;
  for b in select * from jsonb_array_elements(preview->'beneficiaries') loop
    insert into public.loan_profit_period_allocations (distribution_id, cycle_id, cycle_member_id, member_id, amount, frozen_at_withdrawal)
    values (created.id, p_cycle_id, (b->>'cycle_member_id')::uuid, (b->>'member_id')::uuid, (b->>'amount')::numeric, (b->>'frozen_at_withdrawal')::boolean);
  end loop;
  return created;
end;
$$;

create or replace function public.pay_loan_profit_allocation(p_allocation_id uuid, p_idempotency_key text, p_paid_date date, p_liquidity_location text, p_bank_account_id uuid, p_reference text)
returns public.loan_profit_period_allocations
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  alloc public.loan_profit_period_allocations%rowtype;
  dist public.loan_profit_period_distributions%rowtype;
  op public.financial_operations%rowtype;
  breakdown jsonb;
  complement numeric(18,2);
begin
  if auth.uid() is null then raise exception 'Debe iniciar sesion.'; end if;
  select * into alloc from public.loan_profit_period_allocations where id = p_allocation_id;
  if alloc.id is null then raise exception 'Asignacion no encontrada.'; end if;
  select * into dist from public.loan_profit_period_distributions where id = alloc.distribution_id;
  if not public.current_user_is_workspace_admin(dist.workspace_id) then raise exception 'No tiene permiso sobre este workspace.'; end if;
  -- All distribution writes lock the cycle before the publication and allocation.
  perform 1 from public.cycles where id = dist.cycle_id for update;
  select * into dist from public.loan_profit_period_distributions where id = alloc.distribution_id for update;
  select * into alloc from public.loan_profit_period_allocations where id = p_allocation_id for update;
  if alloc.paid_operation_id is not null then return alloc; end if;
  if dist.status = 'reversed' then raise exception 'El reparto fue revertido.'; end if;
  if alloc.amount <= 0 then raise exception 'Este socio no tiene utilidad por pagar.'; end if;
  if p_liquidity_location not in ('bank', 'cash') or (p_liquidity_location = 'bank' and p_bank_account_id is null) then raise exception 'Indique de donde sale el dinero.'; end if;
  if p_paid_date is null or p_paid_date < dist.cut_date then raise exception 'Fecha de pago invalida.'; end if;
  if public.cash_available_at(dist.cycle_id, p_paid_date, p_liquidity_location, p_bank_account_id) < alloc.amount then
    raise exception 'No hay dinero suficiente en % para pagar % a este socio.', case when p_liquidity_location = 'bank' then 'esa cuenta' else 'efectivo' end, alloc.amount;
  end if;
  select item into breakdown from jsonb_array_elements(dist.snapshot->'beneficiaries') item
  where item->>'cycle_member_id' = alloc.cycle_member_id::text;
  complement := coalesce((breakdown->>'withdrawal_complement')::numeric, 0);
  op := public.create_b_operation(
    dist.workspace_id, dist.cycle_id, p_idempotency_key, 'loan_profit_period_paid', p_paid_date,
    'loan_profit_period_allocations', alloc.id,
    jsonb_build_object('allocation_id', alloc.id, 'distribution_id', dist.id, 'member_id', alloc.member_id, 'amount', alloc.amount, 'reference', coalesce(p_reference, ''),
      'withdrawal_complement', complement, 'withdrawal_settlement_id', breakdown->'withdrawal_settlement_id',
      'withdrawal_complement_sources', coalesce(breakdown->'withdrawal_complement_sources', '[]'::jsonb)),
    jsonb_build_array(
      jsonb_build_object('account', 'utility_distribution_payable', 'amount', alloc.amount - complement, 'member_id', alloc.member_id),
      jsonb_build_object('account', 'utility_distribution_payable', 'amount', complement, 'member_id', alloc.member_id),
      jsonb_build_object('account', 'cash', 'amount', -alloc.amount, 'liquidity_location', p_liquidity_location, 'bank_account_id', p_bank_account_id, 'member_id', alloc.member_id)
    )
  );
  update public.loan_profit_period_allocations
  set paid_operation_id = op.id, paid_date = p_paid_date, paid_reference = nullif(trim(coalesce(p_reference, '')), ''), paid_location = p_liquidity_location
  where id = alloc.id returning * into alloc;
  if not exists (select 1 from public.loan_profit_period_allocations a where a.distribution_id = dist.id and a.amount > 0 and a.paid_operation_id is null) then
    update public.loan_profit_period_distributions set status = 'paid', paid_date = p_paid_date where id = dist.id;
  end if;
  return alloc;
end;
$$;

create or replace function public.pay_loan_profit_periods(p_distribution_id uuid, p_idempotency_key text, p_paid_date date, p_liquidity_location text, p_bank_account_id uuid, p_reference text)
returns public.loan_profit_period_distributions
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  dist public.loan_profit_period_distributions%rowtype;
  a record;
begin
  if auth.uid() is null then raise exception 'Debe iniciar sesion.'; end if;
  select * into dist from public.loan_profit_period_distributions where id = p_distribution_id;
  if dist.id is null then raise exception 'Reparto no encontrado.'; end if;
  if not public.current_user_is_workspace_admin(dist.workspace_id) then raise exception 'No tiene permiso sobre este workspace.'; end if;
  perform 1 from public.cycles where id = dist.cycle_id for update;
  select * into dist from public.loan_profit_period_distributions where id = p_distribution_id for update;
  if dist.status = 'reversed' then raise exception 'El reparto fue revertido.'; end if;
  for a in select id from public.loan_profit_period_allocations where distribution_id = dist.id and amount > 0 and paid_operation_id is null order by id loop
    perform public.pay_loan_profit_allocation(a.id, trim(p_idempotency_key) || ':' || a.id, p_paid_date, p_liquidity_location, p_bank_account_id, p_reference);
  end loop;
  select * into dist from public.loan_profit_period_distributions where id = p_distribution_id;
  return dist;
end;
$$;

create or replace function public.reverse_loan_profit_periods(p_distribution_id uuid, p_idempotency_key text, p_reason text)
returns public.loan_profit_period_distributions
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  dist public.loan_profit_period_distributions%rowtype;
  op public.financial_operations%rowtype;
begin
  if auth.uid() is null then raise exception 'Debe iniciar sesion.'; end if;
  select * into dist from public.loan_profit_period_distributions where id = p_distribution_id;
  if dist.id is null then raise exception 'Reparto no encontrado.'; end if;
  if not public.current_user_is_workspace_admin(dist.workspace_id) then raise exception 'No tiene permiso sobre este workspace.'; end if;
  perform 1 from public.cycles where id = dist.cycle_id for update;
  select * into dist from public.loan_profit_period_distributions where id = p_distribution_id for update;
  if dist.status = 'reversed' then return dist; end if;
  if nullif(trim(coalesce(p_reason, '')), '') is null then raise exception 'Indique el motivo de la correccion.'; end if;
  if exists (select 1 from public.loan_profit_period_allocations a where a.distribution_id = dist.id and a.paid_operation_id is not null) then
    raise exception 'Ya se pago utilidad a uno o mas socios: no se puede deshacer el reparto sin una politica de recuperacion.';
  end if;
  if exists (select 1 from public.member_settlements s where s.cycle_id = dist.cycle_id and s.status <> 'reversed' and s.cut_date >= dist.cut_date) then
    raise exception 'Ya hay liquidaciones de cierre que dependen de este reparto.';
  end if;
  op := public.create_b_operation(
    dist.workspace_id, dist.cycle_id, p_idempotency_key, 'loan_profit_period_reversed', dist.cut_date,
    'loan_profit_period_distributions', dist.id,
    jsonb_build_object('distribution_id', dist.id, 'reason', trim(p_reason), 'reverses_operation_id', dist.operation_id, 'withdrawal_complement_total',
      coalesce(dist.snapshot->'withdrawal_complement_total', '0'::jsonb)),
    (select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
        'account', le.account, 'amount', -le.amount, 'member_id', le.member_id, 'loan_id', le.loan_id, 'prize_id', le.prize_id,
        'liquidity_location', case when le.account = 'cash' then le.liquidity_location end,
        'bank_account_id', case when le.account = 'cash' then le.bank_account_id end))), '[]'::jsonb)
      from public.ledger_entries le where le.operation_id = dist.operation_id)
  );
  update public.loan_profit_period_distributions set status = 'reversed', reversed_operation_id = op.id, reversal_reason = trim(p_reason)
  where id = dist.id returning * into dist;
  return dist;
end;
$$;

create or replace function public.natillera_release_schema() returns text
language sql immutable set search_path = ''
as $$ select '20261208235848'::text $$;

notify pgrst, 'reload schema';
