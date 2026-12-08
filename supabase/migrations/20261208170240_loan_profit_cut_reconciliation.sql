-- Reconcile the historical cost and distribution of interest without rewriting a posted operation.
-- A settlement reversed after an as-of date still existed on that date.
create function public.loan_profit_settlements_at(p_cycle_id uuid, p_cut_date date)
returns setof public.member_settlements
language sql stable
set search_path = ''
as $$
  select s.*
  from public.member_settlements s
  left join public.financial_operations rev on rev.reverses_operation_id = s.operation_id
  where s.cycle_id = p_cycle_id
    and s.cut_date <= p_cut_date
    and (rev.id is null or rev.effective_date > p_cut_date)
    and (s.status <> 'reversed' or rev.id is not null);
$$;

create or replace function public.fin_ea_accrued(p_cycle_id uuid, p_at date)
returns numeric
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select round(coalesce(sum(sc.amount * (power(1.12::double precision,
      greatest(0, least(p_at, coalesce(st.cut_date, p_at)) - sc.effective_date)::double precision / 365.0) - 1)), 0)::numeric, 2)
  from public.savings_contributions sc
  join public.cycle_members cm on cm.id = sc.cycle_member_id
  left join lateral (
    select ms.cut_date from public.loan_profit_settlements_at(p_cycle_id, p_at) ms
    where ms.cycle_member_id = cm.id
    order by ms.cut_date limit 1
  ) st on true
  where sc.cycle_id = p_cycle_id
    and sc.status = 'posted'
    and cm.economic_mode = 'fixed_yield'
    and sc.effective_date <= least(p_at, coalesce(st.cut_date, p_at))
$$;

create function public.loan_profit_shares_at(p_cycle_id uuid, p_cut_date date, p_freezing boolean)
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
    select fo.id as op_id, fo.effective_date as op_date, round(-sum(le.amount), 2) as fund
    from public.financial_operations fo
    join public.ledger_entries le on le.operation_id = fo.id and le.account = 'member_loan_profit_fund'
    where fo.cycle_id = p_cycle_id
      and fo.effective_date <= p_cut_date
      and fo.operation_type in ('loan_payment', 'loan_prepayment', 'member_settlement_confirmed', 'legacy_loan_interest_correction')
      -- The freeze uses the same basis for all withdrawals on this civil date.
      and not (p_freezing and fo.operation_type = 'member_settlement_confirmed' and fo.effective_date = p_cut_date)
      and not exists (
        select 1 from public.financial_operations rev
        where rev.reverses_operation_id = fo.id and rev.effective_date <= p_cut_date
      )
    group by fo.id, fo.effective_date
    having -sum(le.amount) > 0
    order by fo.effective_date, fo.id
  loop
    -- FIN-06: el 12 % EA ya cubierto por retirados (descontado de su parte congelada) cuenta como reservado.
    need := greatest(0, public.fin_ea_accrued(p_cycle_id, op.op_date) - reserved - coalesce((
      select sum(coalesce((s.snapshot->>'loan_profit_ea_charge')::numeric, 0)) from public.loan_profit_settlements_at(p_cycle_id, p_cut_date) s
      where s.cut_date < op.op_date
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

create or replace function public.loan_profit_shares(p_cycle_id uuid, p_cut_date date)
returns table (operation_id uuid, effective_date date, cycle_member_id uuid, member_id uuid, amount numeric, kind text)
language sql stable security definer
set search_path = ''
as $$
  select * from public.loan_profit_shares_at(p_cycle_id, p_cut_date, false);
$$;

-- Same-day settlement proceeds have no approved withdrawal allocation rule.
-- Freeze the undisputed basis. Any delta against the full closing ledger remains blocked.
create function public.loan_profit_freeze_quote(p_cycle_member_id uuid, p_cycle_id uuid, p_cut_date date)
returns table (gross numeric, ea_charge numeric, frozen numeric)
language sql stable
set search_path = ''
as $$
  with shares as materialized (
    select * from public.loan_profit_shares_at(p_cycle_id, p_cut_date, true)
  ), previous as materialized (
    select * from public.loan_profit_settlements_at(p_cycle_id, p_cut_date) s where s.cut_date < p_cut_date
  ), pool as (
    select sh.cycle_member_id, sum(sh.amount) * 100 as cents
    from shares sh
    where sh.kind = 'collective'
      and not exists (select 1 from previous s where s.cycle_member_id = sh.cycle_member_id)
    group by sh.cycle_member_id
  ), costs as (
    select case when p_cut_date < c.closes_on then greatest(0,
      public.fin_ea_accrued(p_cycle_id, p_cut_date)
      - coalesce((select sum(sh.amount) from shares sh where sh.kind = 'ea_reserve'), 0)
      - coalesce((select sum((s.snapshot->>'loan_profit_ea_charge')::numeric) from previous s), 0)
    ) * 100 else 0 end as cents
    from public.cycles c where c.id = p_cycle_id
  ), exact_allocations as (
    select p.cycle_member_id, p.cents,
      least(costs.cents, sum(p.cents) over ()) as target,
      least(costs.cents, sum(p.cents) over ()) * p.cents / nullif(sum(p.cents) over (), 0) as prorata
    from pool p cross join costs
    where p.cents > 0
  ), ranked as (
    select a.*,
      row_number() over (order by a.prorata - floor(a.prorata) desc, m.display_name, a.cycle_member_id) as rank,
      a.target - sum(floor(a.prorata)) over () as pennies
    from exact_allocations a
    join public.cycle_members cm on cm.id = a.cycle_member_id
    join public.members m on m.id = cm.member_id
  ), result as (
    select (select sum(sh.amount) from shares sh where sh.kind = 'collective' and sh.cycle_member_id = p_cycle_member_id) as gross,
      (select (floor(r.prorata) + case when r.rank <= r.pennies then 1 else 0 end) / 100 from ranked r
        where r.cycle_member_id = p_cycle_member_id) as charge
  )
  select coalesce(result.gross, 0), coalesce(result.charge, 0), coalesce(result.gross, 0) - coalesce(result.charge, 0)
  from result;
$$;

revoke all on function public.loan_profit_settlements_at(uuid,date), public.loan_profit_shares_at(uuid,date,boolean),
  public.loan_profit_freeze_quote(uuid,uuid,date), public.loan_profit_shares(uuid,date)
  from public, anon, authenticated;

-- The current quote chain reaches this internal function. Replace only its freeze block.
do $migration$
declare
  definition text;
  start_marker text := '      -- FIN-05: derecho congelado sobre utilidad de prestamos cobrada hasta el corte';
  end_marker text := E'\n    end if;\n  else\n    recognized_yield := recognized_yield + prize_credit_yield;';
  start_pos integer;
  end_pos integer;
begin
  select replace(pg_get_functiondef('public.completion_preview_base(uuid,date,numeric,numeric,numeric)'::regprocedure),
    E'\r\n', E'\n') into definition;
  start_pos := strpos(definition, start_marker);
  end_pos := strpos(definition, end_marker);
  if start_pos = 0 or end_pos <= start_pos
     or strpos(substring(definition from start_pos for end_pos - start_pos), 'into lp_pool') = 0 then
    raise exception 'No se encontró el bloque de congelamiento FIN-05/06 esperado.';
  end if;
  definition := overlay(definition placing $freeze$      select q.gross, q.ea_charge, q.frozen into loan_gross, loan_charge, loan_frozen
      from public.loan_profit_freeze_quote(cm.id, cm.cycle_id, p_cut_date) q;$freeze$
    from start_pos for end_pos - start_pos);
  definition := replace(definition, '    ''loan_profit_frozen'', loan_frozen,',
    E'    ''loan_profit_frozen'', loan_frozen,
    ''loan_profit_freeze_basis'', ''fin05-civil-day-undisputed-v1'',');
  execute definition;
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

  create temporary table if not exists fin05_members (cycle_member_id uuid, member_id uuid, display_name text, share numeric(18,2), frozen boolean, frozen_amount numeric(18,2), unresolved boolean, final_amount numeric(18,2), settlement_id uuid, ea_charge numeric(18,2)) on commit drop;
  delete from pg_temp.fin05_members where true;
  insert into pg_temp.fin05_members
  select cm.id, cm.member_id, m.display_name,
         round(coalesce((select sum(sh.amount) from pg_temp.fin05_shares sh where sh.cycle_member_id = cm.id and sh.kind = 'collective'), 0), 2),
         st.id is not null and st.cut_date < target_cycle.closes_on,
         case when st.id is not null and st.cut_date < target_cycle.closes_on then coalesce((st.snapshot->>'loan_profit_frozen')::numeric, null) end,
         st.id is not null and st.cut_date < target_cycle.closes_on and not (st.snapshot ? 'loan_profit_frozen'),
         0, st.id, coalesce((st.snapshot->>'loan_profit_ea_charge')::numeric, 0)
  from public.cycle_members cm
  join public.members m on m.id = cm.member_id
  left join lateral (
    select ms.id, ms.cut_date, ms.snapshot from public.loan_profit_settlements_at(p_cycle_id, p_cut_date) ms
    where ms.cycle_member_id = cm.id order by ms.cut_date, ms.id limit 1
  ) st on true
  where cm.cycle_id = p_cycle_id and cm.economic_mode = 'collective' and cm.participates_in_loan_profit;

  update pg_temp.fin05_members set final_amount = coalesce(frozen_amount, share) where frozen;
  select round(coalesce(sum(final_amount) filter (where frozen), 0), 2), round(coalesce(sum(share) filter (where not frozen), 0), 2)
  into frozen_total, active_pool from pg_temp.fin05_members;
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
    from pg_temp.fin05_members where not frozen
  ), target as (
    select greatest(0, round(active_pool * 100) - round(least(deficit, active_pool) * 100)) as tc, nullif(round(active_pool * 100), 0) as pc
  ), alloc as (
    select b.cycle_member_id, b.rn, floor(b.sc * t.tc / t.pc) as cents, t.tc from base b cross join target t where t.pc is not null
  ), rem as (
    select a.*, a.tc - sum(a.cents) over () as remainder from alloc a
  )
  update pg_temp.fin05_members fm set final_amount = round((r.cents + case when r.rn <= r.remainder then 1 else 0 end) / 100.0, 2)
  from rem r where fm.cycle_member_id = r.cycle_member_id;

  select count(*) filter (where fm.unresolved) into unresolved from pg_temp.fin05_members as fm;
  select count(*) into old_distributions from public.loan_profit_distributions d where d.cycle_id = p_cycle_id and d.status <> 'reversed';

  select coalesce(jsonb_agg(jsonb_build_object('cycle_member_id', cycle_member_id, 'member_id', member_id, 'display_name', display_name,
            'share', share, 'amount', final_amount, 'frozen_at_withdrawal', frozen) order by display_name, cycle_member_id), '[]'::jsonb)
  into beneficiaries from pg_temp.fin05_members;

  select coalesce(sum(fm.final_amount), 0) into collective_total from pg_temp.fin05_members fm;
  select coalesce(-sum(le.amount), 0) into ledger_fund
  from public.ledger_entries le
  join public.financial_operations fo on fo.id = le.operation_id
  where fo.cycle_id = p_cycle_id and fo.effective_date <= p_cut_date and le.account = 'member_loan_profit_fund';

  ledger_difference := ledger_fund - fund_total;
  unexplained := ledger_fund + admin_cover - ea_total - collective_total - no_beneficiary;
  select coalesce(jsonb_agg(jsonb_build_object(
    'settlement_id', fm.settlement_id, 'cycle_member_id', fm.cycle_member_id,
    'calculated_share', fm.share, 'frozen_amount', fm.final_amount,
    'ea_charge', fm.ea_charge, 'difference', fm.share - fm.final_amount - fm.ea_charge
  ) order by fm.cycle_member_id), '[]'::jsonb) into frozen_differences
  from pg_temp.fin05_members fm
  where fm.frozen and not fm.unresolved and fm.share <> fm.final_amount + fm.ea_charge;

  snapshot := jsonb_build_object(
    'rule_version', 'fin05-loan-profit-periods-reconciled-v1',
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
    'active_total', round(coalesce((select sum(final_amount) from pg_temp.fin05_members where not frozen), 0), 2),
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
    if (b->>'amount')::numeric > 0 then
      entries := entries || jsonb_build_array(jsonb_build_object('account', 'utility_distribution_payable', 'amount', -(b->>'amount')::numeric, 'member_id', (b->>'member_id')::uuid));
    end if;
  end loop;
  op := public.create_b_operation(
    target_cycle.workspace_id, p_cycle_id, p_idempotency_key, 'loan_profit_period_confirmed', p_cut_date,
    'loan_profit_period_distributions', created.id,
    jsonb_build_object('distribution_id', created.id, 'collective_total', collective, 'ea_obligation', ea, 'admin_cover', cover,
      'retained_amount', preview->'retained_amount', 'retained_reason', preview->'retained_reason',
      'rule_version', preview->'rule_version', 'preview_hash', p_preview_hash),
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

create or replace function public.natillera_release_schema() returns text
language sql immutable set search_path = ''
as $$ select '20261208170240'::text $$;
