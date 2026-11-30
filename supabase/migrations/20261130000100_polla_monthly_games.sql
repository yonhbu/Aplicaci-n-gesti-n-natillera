begin;

-- Each recorded award is evidence of one game. No history is consolidated or reposted.
alter table public.polla_activities add unique (workspace_id, cycle_id, id);
create table public.polla_games (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null,
  cycle_id uuid not null,
  activity_id uuid not null,
  game_type text not null check (length(trim(game_type)) between 1 and 120),
  played_on date check (isfinite(played_on)),
  created_at timestamptz not null default now(),
  unique (workspace_id, cycle_id, activity_id, id),
  foreign key (workspace_id, cycle_id, activity_id) references public.polla_activities (workspace_id, cycle_id, id)
);
alter table public.polla_games enable row level security;
create policy polla_games_read on public.polla_games for select to authenticated
  using (public.current_user_is_workspace_admin(workspace_id));
revoke all on public.polla_games from public, anon, authenticated;
grant select on public.polla_games to authenticated;

alter table public.polla_prizes add column game_id uuid;
insert into public.polla_games (id, workspace_id, cycle_id, activity_id, game_type, played_on, created_at)
select p.id, p.workspace_id, p.cycle_id, p.activity_id,
  left(coalesce(nullif(trim(p.legacy_game), ''), nullif(trim(p.legacy_type), ''), 'Histórico · ' || trim(a.name)), 120),
  p.awarded_at, p.created_at
from public.polla_prizes p join public.polla_activities a on a.id = p.activity_id;
update public.polla_prizes set game_id = id;
alter table public.polla_prizes alter column game_id set not null,
  add foreign key (workspace_id, cycle_id, activity_id, game_id)
  references public.polla_games (workspace_id, cycle_id, activity_id, id);
create unique index polla_prizes_one_current_per_game on public.polla_prizes (game_id) where status <> 'reversed';
create index polla_activities_period on public.polla_activities (cycle_id, period_year, period_month);
create index polla_games_cycle on public.polla_games (cycle_id, played_on, id);
create index polla_pool_entries_by_cycle on public.ledger_entries (cycle_id, polla_activity_id, operation_id)
  where account = 'polla_pool';

-- Prevent clients from changing the month of already-funded activities or fabricating rights.
revoke insert, update, delete on public.polla_activities, public.polla_participants from public, anon, authenticated;

create or replace function public.fin04_validate_polla_prize() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if tg_op = 'INSERT' then
    -- Compatibility for the privileged historical importer and historical fixtures.
    if new.game_id is null then
      select p.game_id into new.game_id from public.polla_prizes p where p.workspace_id = new.workspace_id
        and p.legacy_id = new.legacy_id;
      if new.game_id is null then
        insert into public.polla_games (id, workspace_id, cycle_id, activity_id, game_type, played_on, created_at)
        select new.id, new.workspace_id, new.cycle_id, a.id,
          left(coalesce(nullif(trim(new.legacy_game), ''), nullif(trim(new.legacy_type), ''), 'Histórico · ' || trim(a.name)), 120),
          new.awarded_at, new.created_at from public.polla_activities a where a.id = new.activity_id;
        new.game_id := new.id;
      end if;
    end if;
  elsif old.legacy_payment_status = 'historical_payment_unverified'
      and new.legacy_payment_status = 'historical_payment_unverified'
      and new.status is distinct from old.status and new.status <> 'reversed' then
    raise exception 'Premio historico sin verificar: confirme primero si se entrego antes de liquidarlo, acreditarlo o pagarlo.';
  end if;
  return new;
end $$;

-- Compare book balance with posted receipts and active gross awards, independently of game dates.
create function public.polla_monthly_budget(p_cycle_id uuid)
returns table (period_year integer, period_month integer, collected numeric, consumed numeric,
  available numeric, discrepancy numeric, issue boolean)
language sql stable set search_path = public, pg_temp as $$
  with activities as (
    select id, a.period_year, a.period_month, cancelled_at from public.polla_activities a where cycle_id = p_cycle_id
  ), receipts as (
    select c.activity_id, sum(c.amount) as amount from public.polla_contributions c
    where c.cycle_id = p_cycle_id and c.status = 'posted' group by c.activity_id
  ), awards as (
    select p.activity_id, sum(p.gross_amount) as amount from public.polla_prizes p
    where p.cycle_id = p_cycle_id and p.status <> 'reversed' group by p.activity_id
  ), book as (
    select l.polla_activity_id, -sum(l.amount) as amount from public.ledger_entries l
    where l.cycle_id = p_cycle_id and l.account = 'polla_pool' group by l.polla_activity_id
  ), per_activity as (
    select a.*, coalesce(r.amount, 0) as collected, coalesce(p.amount, 0) as consumed,
      coalesce(b.amount, 0) as available
    from activities a left join receipts r on r.activity_id = a.id
    left join awards p on p.activity_id = a.id left join book b on b.polla_activity_id = a.id
  )
  select a.period_year, a.period_month, sum(a.collected), sum(a.consumed), sum(a.available),
    sum(a.available - a.collected + a.consumed),
    sum(a.available) < 0 or bool_or(a.available <> a.collected - a.consumed
      or (a.cancelled_at is not null and (a.collected <> 0 or a.consumed <> 0 or a.available <> 0)))
  from per_activity a group by a.period_year, a.period_month
$$;

create function public.polla_monthly_reconciliation(p_cycle_id uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare c public.cycles; result jsonb; assigned numeric; other_periods numeric; pool numeric;
begin
  select * into c from public.cycles where id = p_cycle_id;
  if c.id is null or not public.current_user_is_workspace_admin(c.workspace_id) then
    raise exception 'No tiene permiso sobre este workspace.';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('period_year', b.period_year, 'period_month', b.period_month,
    'collected', b.collected::text, 'consumed', b.consumed::text, 'available', b.available::text,
    'discrepancy', b.discrepancy::text, 'issue', b.issue) order by b.period_year, b.period_month), '[]'),
    coalesce(sum(b.available) filter (where b.period_year = c.year), 0),
    coalesce(sum(b.available) filter (where b.period_year <> c.year), 0)
  into result, assigned, other_periods from public.polla_monthly_budget(c.id) b;
  select coalesce(-sum(amount), 0) into pool from public.ledger_entries where cycle_id = c.id and account = 'polla_pool';
  return jsonb_build_object('months', result, 'global_pool', pool::text, 'assigned_pool', assigned::text,
    'other_period_pool', other_periods::text, 'unassigned_pool', (pool - assigned - other_periods)::text);
end $$;

-- A right is supported by dated, posted money, or a V10 attribution backed by its still-posted source.
create function public.polla_winner_rights(p_cycle_id uuid, p_year integer, p_month integer, p_date date)
returns table (cycle_member_id uuid, paid numeric)
language sql stable set search_path = public, pg_temp as $$
  with eligible_amounts as (
    select c.cycle_member_id, c.amount, c.paid_date as eligible_on, c.paid_date
    from public.polla_contributions c join public.polla_activities a on a.id = c.activity_id
    where a.cycle_id = p_cycle_id and c.cycle_id = p_cycle_id and a.period_year = p_year and a.period_month = p_month
      and a.cancelled_at is null and c.status = 'posted' and c.cycle_member_id is not null
      and not coalesce(c.legacy_collective, false)
      and (select coalesce(-sum(l.amount),0) from public.ledger_entries l where l.operation_id = c.operation_id
        and l.account = 'polla_pool' and l.cycle_id = c.cycle_id and l.polla_activity_id = c.activity_id) = c.amount
    union all
    select r.cycle_member_id, r.amount, r.eligible_on, c.paid_date
    from public.polla_historical_rights r join public.polla_contributions c on c.id = r.contribution_id
    join public.polla_activities a on a.id = r.activity_id
    where a.cycle_id = p_cycle_id and c.cycle_id = p_cycle_id and c.activity_id = a.id
      and a.period_year = p_year and a.period_month = p_month and a.cancelled_at is null
      and c.status = 'posted' and c.legacy_collective and c.cycle_member_id is null
  )
  select e.cycle_member_id, sum(e.amount)
  from eligible_amounts e join public.cycle_members cm on cm.id = e.cycle_member_id and cm.cycle_id = p_cycle_id
  where e.eligible_on <= p_date and e.paid_date <= p_date
    and not exists (select 1 from public.member_settlements s where s.cycle_member_id = cm.id
      and s.status <> 'reversed' and s.cut_date < e.eligible_on)
  group by e.cycle_member_id
$$;

-- Spend capacity is the lowest booked balance from the requested day onward, locally and globally.
-- This also prevents a backdated award from consuming receipts or prize reversals posted later.
create function public.polla_spend_capacity(p_cycle_id uuid, p_year integer, p_month integer, p_date date)
returns numeric language sql stable set search_path = public, pg_temp as $$
  with daily as (
    select greatest(o.effective_date, p_date) as day, -sum(l.amount) as total,
      coalesce(-sum(l.amount) filter (where a.period_year = p_year and a.period_month = p_month), 0) as monthly
    from public.ledger_entries l join public.financial_operations o on o.id = l.operation_id
    left join public.polla_activities a on a.id = l.polla_activity_id and a.cycle_id = l.cycle_id
    where l.cycle_id = p_cycle_id and l.account = 'polla_pool' group by 1
    union all select p_date, 0, 0
  ), balances as (
    select sum(total) over (order by day) as total, sum(monthly) over (order by day) as monthly from daily
  )
  select least(min(total), min(monthly)) from balances
$$;

create function public.polla_game_options(p_cycle_id uuid, p_month integer, p_played_on date)
returns jsonb language plpgsql stable security definer set search_path = public, pg_temp as $$
declare c public.cycles;
begin
  select * into c from public.cycles where id = p_cycle_id;
  if c.id is null or not public.current_user_is_workspace_admin(c.workspace_id) then
    raise exception 'No tiene permiso sobre este workspace.';
  end if;
  if p_month is null or p_month not between 1 and 12 or p_played_on is null
     or not isfinite(p_played_on) or p_played_on < c.starts_on or p_played_on > public.fin_civil_today() then
    raise exception 'Fecha o mes de juego inválido.';
  end if;
  return jsonb_build_object('commission', '5000',
    'spendable', public.polla_spend_capacity(c.id, c.year, p_month, p_played_on)::text,
    'winner_ids', (select coalesce(jsonb_agg(r.cycle_member_id order by r.cycle_member_id), '[]')
      from public.polla_winner_rights(c.id, c.year, p_month, p_played_on) r where r.paid >= 10000));
end $$;

create function public.polla_record_game(p_activity_id uuid, p_winner uuid, p_key text,
  p_gross numeric, p_date date, p_type text, p_credit boolean)
returns public.polla_prizes language plpgsql security definer set search_path = public, pg_temp as $$
declare a public.polla_activities; c public.cycles; winner public.cycle_members;
  g public.polla_games; prize public.polla_prizes; op public.financial_operations;
  budget record; commission constant numeric := 5000; net numeric; game_type text;
begin
  select * into a from public.polla_activities where id = p_activity_id;
  if a.id is null or not public.current_user_is_workspace_admin(a.workspace_id) then
    raise exception 'No tiene permiso sobre este workspace.';
  end if;
  -- Same lock order as settlements and reversals. The RPC holds the lock through posting and crediting.
  select * into c from public.cycles where id = a.cycle_id for no key update;
  select * into a from public.polla_activities where id = p_activity_id for update;
  game_type := coalesce(trim(p_type), left(trim(a.name), 120));
  select * into prize from public.polla_prizes where workspace_id = a.workspace_id and idempotency_key = trim(p_key);
  if prize.id is not null then
    select * into g from public.polla_games where id = prize.game_id;
    select * into op from public.financial_operations where id = prize.award_operation_id;
    if prize.activity_id = a.id and prize.winner_cycle_member_id = p_winner and prize.gross_amount = p_gross
      and prize.awarded_at = p_date and (p_type is null or g.game_type = game_type)
      and (not (op.payload ? 'credit_at_award') or (op.payload->>'credit_at_award')::boolean = p_credit) then
      return prize;
    end if;
    raise exception 'La clave de idempotencia del premio ya existe con otro contenido.';
  end if;
  if c.status <> 'active' or a.status = 'closed' or a.cancelled_at is not null or a.period_year <> c.year then
    raise exception 'El período seleccionado no admite nuevos juegos.';
  end if;
  if p_date is null or not isfinite(p_date) or p_date < c.starts_on or p_date > public.fin_civil_today() then
    raise exception 'Fecha de premio inválida.';
  end if;
  perform public.assert_money_2(p_gross, 'premio bruto', true);
  if p_gross = 'Infinity'::numeric or p_gross >= 10000000000000000 then raise exception 'Premio bruto fuera de rango.'; end if;
  if p_gross < commission then raise exception 'El premio bruto debe cubrir la comisión de $5.000.'; end if;
  if length(game_type) not between 1 and 120 then raise exception 'Indique el tipo de juego (máximo 120 caracteres).'; end if;
  select * into winner from public.cycle_members where id = p_winner and cycle_id = c.id and workspace_id = c.workspace_id;
  if winner.id is null or not exists (select 1 from public.polla_winner_rights(c.id, c.year, a.period_month, p_date) r
    where r.cycle_member_id = p_winner and r.paid >= 10000) then
    raise exception 'El ganador no tiene pagada completa la polla de este mes ($10.000) a la fecha del juego.';
  end if;
  select * into budget from public.polla_monthly_budget(c.id) b where b.period_year = c.year and b.period_month = a.period_month;
  if budget.issue then raise exception 'El presupuesto mensual tiene una incidencia de conciliación.'; end if;
  if p_gross > public.polla_spend_capacity(c.id, c.year, a.period_month, p_date) then
    raise exception 'El premio bruto supera el presupuesto disponible para este mes y fecha.';
  end if;

  net := p_gross - commission;
  insert into public.polla_games (workspace_id, cycle_id, activity_id, game_type, played_on)
  values (a.workspace_id, c.id, a.id, game_type, p_date) returning * into g;
  op := public.create_b_operation(a.workspace_id, c.id, p_key, 'polla_prize_awarded', p_date, 'polla_activities', a.id,
    jsonb_build_object('activity_id', a.id, 'game_id', g.id, 'winner_cycle_member_id', winner.id,
      'gross', p_gross, 'commission', commission, 'net', net, 'credit_at_award', p_credit),
    jsonb_build_array(
      jsonb_build_object('account', 'polla_pool', 'amount', p_gross, 'polla_activity_id', a.id),
      jsonb_build_object('account', 'admin_payable', 'amount', -commission, 'polla_activity_id', a.id),
      jsonb_build_object('account', 'prizes_payable', 'amount', -net, 'polla_activity_id', a.id)));
  insert into public.polla_prizes (workspace_id, cycle_id, activity_id, game_id, winner_cycle_member_id,
    award_operation_id, idempotency_key, gross_amount, admin_commission, net_amount, awarded_at, status)
  values (a.workspace_id, c.id, a.id, g.id, winner.id, op.id, trim(p_key), p_gross, commission, net, p_date,
    case when net = 0 then 'settled' else 'pending_payment' end) returning * into prize;
  update public.polla_activities set status = 'awarded' where id = a.id and status = 'open';
  if p_credit and net > 0 and not exists (select 1 from public.member_settlements s
    where s.cycle_member_id = winner.id and s.status <> 'reversed') then
    perform public.credit_polla_prize_to_capital(prize.id, trim(p_key) || ':capital', p_date);
    select * into prize from public.polla_prizes where id = prize.id;
  end if;
  return prize;
end $$;

create function public.register_polla_game(p_activity_id uuid, p_winner_cycle_member_id uuid,
  p_idempotency_key text, p_gross_amount numeric, p_played_on date, p_game_type text)
returns public.polla_prizes language sql security definer set search_path = public, pg_temp as $$
  select public.polla_record_game($1, $2, $3, $4, $5, coalesce($6, ''), true)
$$;
create or replace function public.award_polla_prize(p_activity_id uuid, p_winner_cycle_member_id uuid,
  p_idempotency_key text, p_gross_amount numeric, p_awarded_at date)
returns public.polla_prizes language sql security definer set search_path = public, pg_temp as $$
  select public.polla_record_game($1, $2, $3, $4, $5, null, false)
$$;
create or replace function public.award_polla_prize_to_capital(p_activity_id uuid, p_winner_cycle_member_id uuid,
  p_idempotency_key text, p_gross_amount numeric, p_awarded_at date)
returns public.polla_prizes language sql security definer set search_path = public, pg_temp as $$
  select public.polla_record_game($1, $2, $3, $4, $5, null, true)
$$;

-- V10 confirmations and legacy contribution writes share the same cycle lock before any activity lock.
alter function public.confirm_polla_historical_rights(uuid,jsonb,text,text) rename to polla_confirm_historical_v10;
revoke all on function public.polla_confirm_historical_v10(uuid,jsonb,text,text) from public, anon, authenticated;
create function public.confirm_polla_historical_rights(p_activity_id uuid, p_rows jsonb, p_preview_hash text, p_key text)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform 1 from public.cycles c join public.polla_activities a on a.cycle_id = c.id
    where a.id = p_activity_id and public.current_user_is_workspace_admin(a.workspace_id) for no key update of c;
  return public.polla_confirm_historical_v10(p_activity_id,p_rows,p_preview_hash,p_key);
end $$;

revoke all on function public.polla_monthly_budget(uuid), public.polla_winner_rights(uuid,integer,integer,date),
  public.polla_spend_capacity(uuid,integer,integer,date), public.polla_record_game(uuid,uuid,text,numeric,date,text,boolean)
  from public, anon, authenticated;
revoke all on function public.polla_monthly_reconciliation(uuid), public.polla_game_options(uuid,integer,date),
  public.register_polla_game(uuid,uuid,text,numeric,date,text), public.confirm_polla_historical_rights(uuid,jsonb,text,text)
  from public, anon;
grant execute on function public.polla_monthly_reconciliation(uuid), public.polla_game_options(uuid,integer,date),
  public.register_polla_game(uuid,uuid,text,numeric,date,text), public.confirm_polla_historical_rights(uuid,jsonb,text,text)
  to authenticated;

do $$ declare definition text;
begin
  definition := pg_get_functiondef('public.natillera_backup_tables()'::regprocedure);
  execute replace(definition, '''polla_prizes'',', '''polla_games'',''polla_prizes'',');
  if array_position(public.natillera_backup_tables(), 'polla_games') + 1 is distinct from
     array_position(public.natillera_backup_tables(), 'polla_prizes') then
    raise exception 'El inventario de restauración debe cargar juegos antes de premios.';
  end if;
end $$;

notify pgrst, 'reload schema';
commit;
