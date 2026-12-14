-- Dodic points: opt-in per restaurant, verified spend only, no retroactive awards.
create schema if not exists dodic_internal;
revoke all on schema dodic_internal from public;

create table public.dodic_points_programs (
  restaurant_id uuid primary key references public.restaurants(id) on delete cascade,
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  earning_enabled boolean not null default true,
  regular_perk text not null default '' check (char_length(regular_perk) <= 300),
  frequent_perk text not null default '' check (char_length(frequent_perk) <= 300),
  premium_perk text not null default '' check (char_length(premium_perk) <= 300),
  created_at timestamptz not null default now()
);
alter table public.dodic_points_programs enable row level security;
revoke all on public.dodic_points_programs from public, anon, authenticated;
grant select on public.dodic_points_programs to authenticated;
grant insert (restaurant_id,currency,earning_enabled,regular_perk,frequent_perk,premium_perk) on public.dodic_points_programs to authenticated;
grant update (earning_enabled,regular_perk,frequent_perk,premium_perk) on public.dodic_points_programs to authenticated;
create policy dodic_program_read on public.dodic_points_programs for select to authenticated using (true);
create policy dodic_program_insert on public.dodic_points_programs for insert to authenticated
with check (exists(select 1 from public.restaurants r where r.id=restaurant_id and r.owner_id=(select auth.uid())));
create policy dodic_program_update on public.dodic_points_programs for update to authenticated
using (exists(select 1 from public.restaurants r where r.id=restaurant_id and r.owner_id=(select auth.uid())))
with check (exists(select 1 from public.restaurants r where r.id=restaurant_id and r.owner_id=(select auth.uid())));

alter table public.visits
  add column verified_amount numeric(12,2) check (verified_amount >= 0 and verified_amount <= 100000),
  add column verified_reference text check (char_length(verified_reference) <= 120),
  add column points_earned integer not null default 0 check (points_earned >= 0),
  add column points_awarded_at timestamptz;
grant update (verified_amount,verified_reference) on public.visits to authenticated;
create unique index dodic_points_receipt_once on public.visits(restaurant_id, lower(verified_reference)) where points_earned > 0;
create index dodic_points_visit_lookup on public.visits(restaurant_id,customer_id,points_awarded_at) where points_earned > 0;

create function dodic_internal.award_points() returns trigger
language plpgsql security invoker set search_path = '' as $$
declare program_enabled boolean;
begin
  if old.status <> 'pending' then
    if new.status is distinct from old.status or new.verified_amount is distinct from old.verified_amount
      or new.verified_reference is distinct from old.verified_reference then
      raise exception 'This visit has already been reviewed.';
    end if;
    return new;
  end if;
  if new.status = 'pending' then
    if new.verified_amount is not null or new.verified_reference is not null then
      raise exception 'Verify an amount only when approving a visit.';
    end if;
    return new;
  end if;
  if not exists(select 1 from public.restaurants r where r.id=new.restaurant_id and r.owner_id=(select auth.uid())) then
    raise exception 'Only the restaurant owner may review visits.';
  end if;
  new.points_earned := 0;
  new.points_awarded_at := null;
  if new.status = 'approved' then
    select earning_enabled into program_enabled from public.dodic_points_programs where restaurant_id=new.restaurant_id;
    if coalesce(program_enabled,false) and coalesce(new.verified_amount,0)>0 then
      new.verified_reference := nullif(btrim(new.verified_reference),'');
      if new.verified_reference is null then raise exception 'Enter a unique transaction or receipt reference.'; end if;
      new.points_earned := floor(new.verified_amount * case when new.channel='dine_in' then 2 else 1 end)::integer;
      if new.points_earned>0 then new.points_awarded_at := now(); end if;
    else
      new.verified_amount := null;
      new.verified_reference := null;
    end if;
  else
    new.verified_amount := null;
    new.verified_reference := null;
  end if;
  return new;
end $$;
revoke all on function dodic_internal.award_points() from public, anon, authenticated;
create trigger dodic_award_points before update on public.visits for each row execute function dodic_internal.award_points();

create table public.dodic_points_redemptions (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete restrict,
  customer_id uuid not null references public.customers(id) on delete restrict,
  points_used integer not null default 100 check (points_used=100),
  credit_amount numeric(10,2) not null default 5 check (credit_amount=5),
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  created_at timestamptz not null default now()
);
create index dodic_points_redemption_lookup on public.dodic_points_redemptions(restaurant_id,customer_id);
create index dodic_points_redemption_customer on public.dodic_points_redemptions(customer_id);
alter table public.dodic_points_redemptions enable row level security;
revoke all on public.dodic_points_redemptions from public,anon,authenticated;
grant select on public.dodic_points_redemptions to authenticated;
grant insert (restaurant_id,customer_id) on public.dodic_points_redemptions to authenticated;
create policy dodic_points_redemption_read on public.dodic_points_redemptions for select to authenticated
using (customer_id=(select auth.uid()) or exists(select 1 from public.restaurants r where r.id=restaurant_id and r.owner_id=(select auth.uid())));
create policy dodic_points_redemption_insert on public.dodic_points_redemptions for insert to authenticated
with check (exists(select 1 from public.restaurants r where r.id=restaurant_id and r.owner_id=(select auth.uid())));

create function dodic_internal.redeem_points() returns trigger
language plpgsql security invoker set search_path = '' as $$
declare balance bigint;
begin
  if not exists(select 1 from public.restaurants r where r.id=new.restaurant_id and r.owner_id=(select auth.uid())) then
    raise exception 'Only the restaurant owner may redeem points.';
  end if;
  if not exists(select 1 from public.loyalty_memberships m where m.restaurant_id=new.restaurant_id and m.customer_id=new.customer_id) then
    raise exception 'Customer is not enrolled.';
  end if;
  select p.currency into new.currency from public.dodic_points_programs p where p.restaurant_id=new.restaurant_id;
  if new.currency is null then raise exception 'Points program has not been activated.'; end if;
  perform pg_advisory_xact_lock(hashtextextended('dodic-points:'||new.restaurant_id::text||':'||new.customer_id::text,0));
  select coalesce((select sum(v.points_earned) from public.visits v where v.restaurant_id=new.restaurant_id and v.customer_id=new.customer_id and v.status='approved' and v.points_earned>0),0)
    - coalesce((select sum(x.points_used) from public.dodic_points_redemptions x where x.restaurant_id=new.restaurant_id and x.customer_id=new.customer_id),0)
    into balance;
  if balance < 100 then raise exception 'Not enough points for this reward.'; end if;
  return new;
end $$;
revoke all on function dodic_internal.redeem_points() from public,anon,authenticated;
create trigger dodic_redeem_points before insert on public.dodic_points_redemptions for each row execute function dodic_internal.redeem_points();

-- UTC calendar month; monthly gross earned is independent of redemptions.
create view public.dodic_points_balances with (security_invoker=true) as
select m.restaurant_id,m.customer_id,
  coalesce(v.earned,0)-coalesce(x.used,0) as balance,
  coalesce(v.monthly,0) as monthly_points,
  v.customer_display_name
from public.loyalty_memberships m
join public.dodic_points_programs p on p.restaurant_id=m.restaurant_id
left join lateral (
  select sum(a.points_earned) earned,
    sum(a.points_earned) filter (where a.points_awarded_at >= (date_trunc('month',now() at time zone 'UTC') at time zone 'UTC')) monthly,
    max(a.customer_display_name) customer_display_name
  from public.visits a where a.restaurant_id=m.restaurant_id and a.customer_id=m.customer_id and a.status='approved' and a.points_earned>0
) v on true
left join lateral (
  select sum(b.points_used) used from public.dodic_points_redemptions b where b.restaurant_id=m.restaurant_id and b.customer_id=m.customer_id
) x on true;
revoke all on public.dodic_points_balances from public,anon,authenticated;
grant select on public.dodic_points_balances to authenticated;
