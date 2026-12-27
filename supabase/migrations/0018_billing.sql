-- Paid plans: Stripe-backed subscriptions, a payment grace period, and cloud
-- storage limits.
--
--   1. GRACE. A failed card (or a cancelled plan) keeps the paid benefits for
--      14 days before retention drops to free. Without it the hourly GC would
--      delete weeks of clips within an hour of one declined charge.
--   2. LIMITS. Each account has a storage ceiling: free 5 GB, plus 50 GB,
--      pro 100 GB. It is enforced here, in the storage policies, as well as in
--      the sign-upload function, because a node may write to storage directly
--      with its own token. Usage is measured from storage.objects, never from
--      the sizes a node reports.
--
-- Only the service role writes subscriptions (there is no client write
-- policy); apply_stripe_subscription() is the one way Stripe state gets in.

alter table public.subscriptions
  add column if not exists grace_until timestamptz,
  add column if not exists current_period_end timestamptz,
  add column if not exists cancel_at_period_end boolean not null default false;

create unique index if not exists subscriptions_stripe_customer_idx
  on public.subscriptions (stripe_customer_id) where stripe_customer_id is not null;
create unique index if not exists subscriptions_stripe_subscription_idx
  on public.subscriptions (stripe_subscription_id) where stripe_subscription_id is not null;

comment on column public.subscriptions.grace_until is
  'While in the future, a lapsed subscription still counts as its paid plan.';

-- ---------- the plan an account is entitled to right now ----------

create or replace function public.effective_plan(p_owner uuid)
returns text
language sql stable security definer set search_path = ''
as $$
  select coalesce((
    select case
      when s.status in ('active', 'trialing') then s.plan
      when s.grace_until > now() then s.plan
      else 'free'
    end
    from public.subscriptions s where s.owner_id = p_owner
  ), 'free')
$$;

create or replace function public.event_clip_retention_days(p_event_id uuid)
returns int
language sql stable security definer set search_path = ''
as $$
  select public.clip_retention_days(public.effective_plan(s.owner_id))
  from public.events e
  join public.nodes n on n.id = e.node_id
  left join public.sites s on s.id = n.site_id
  where e.id = p_event_id
$$;

-- ---------- Stripe -> subscriptions ----------

create or replace function public.apply_stripe_subscription(
  p_owner uuid,
  p_customer text,
  p_subscription text,
  p_plan text,
  p_status text,
  p_period_end timestamptz,
  p_cancel_at_period_end boolean
)
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  cur public.subscriptions%rowtype;
  v_paid boolean := p_status in ('active', 'trialing');
  v_grace timestamptz;
begin
  select * into cur from public.subscriptions where owner_id = p_owner for update;
  if not found then return 'no_account'; end if;

  -- A checkout whose first payment never went through bought nothing.
  if p_status in ('incomplete', 'incomplete_expired') then return 'ignored'; end if;

  -- News about an older subscription must not disturb the current one.
  if not v_paid
     and cur.stripe_subscription_id is distinct from p_subscription
     and (cur.stripe_subscription_id is not null or cur.plan <> 'free') then
    return 'ignored';
  end if;

  if v_paid then
    v_grace := null;
  elsif cur.status in ('active', 'trialing') and cur.plan <> 'free' then
    -- The clock starts once, when a paid plan first lapses. Later retries and
    -- the final cancellation do not restart it.
    v_grace := now() + interval '14 days';
  else
    v_grace := cur.grace_until;
  end if;

  update public.subscriptions set
    plan = p_plan,
    status = p_status,
    stripe_customer_id = p_customer,
    stripe_subscription_id = p_subscription,
    current_period_end = p_period_end,
    cancel_at_period_end = coalesce(p_cancel_at_period_end, false),
    grace_until = v_grace
  where owner_id = p_owner;
  return 'applied';
end;
$$;

-- ---------- storage limits ----------

create or replace function public.storage_limit_bytes(p_plan text)
returns bigint
language sql immutable set search_path = ''
as $$
  select case p_plan
    when 'pro' then 100000000000
    when 'plus' then 50000000000
    else 5000000000
  end::bigint
$$;

-- Bytes under one node's folder. The COLLATE "C" range matches storage's own
-- (bucket_id, name) index; '0' is the character after '/'.
create or replace function public.node_storage_bytes(p_node uuid)
returns bigint
language sql stable security definer set search_path = ''
as $$
  select coalesce(sum((o.metadata ->> 'size')::bigint), 0)::bigint
  from storage.objects o
  where o.bucket_id in ('event-clips', 'snapshots', 'timeline-exports')
    and o.name collate "C" >= p_node::text || '/'
    and o.name collate "C" < p_node::text || '0'
$$;

create or replace function public.owner_storage_bytes(p_owner uuid)
returns bigint
language sql stable security definer set search_path = ''
as $$
  select coalesce(sum(public.node_storage_bytes(n.id)), 0)::bigint
  from public.nodes n join public.sites s on s.id = n.site_id
  where s.owner_id = p_owner
$$;

-- Is this node's account at its limit? p_headroom lets live view and timeline
-- playback, which need a little short-lived storage, keep working when the
-- clips have filled the account.
create or replace function public.node_storage_full(p_node uuid, p_headroom bigint default 0)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select case
    when o.owner_id is null
      then public.node_storage_bytes(p_node) >= public.storage_limit_bytes('free') + p_headroom
    else public.owner_storage_bytes(o.owner_id)
      >= public.storage_limit_bytes(public.effective_plan(o.owner_id)) + p_headroom
  end
  from (
    select (select s.owner_id from public.nodes n join public.sites s on s.id = n.site_id
            where n.id = p_node) as owner_id
  ) o
$$;

-- For the storage policies: answers only about the calling node.
create or replace function public.my_node_can_store(p_bucket text)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select public.jwt_node_id() is not null and not public.node_storage_full(
    public.jwt_node_id(),
    case when p_bucket = 'event-clips' then 0 else 1000000000 end
  )
$$;

-- For the settings page: answers only about the signed-in account.
create or replace function public.my_storage()
returns table (plan text, used_bytes bigint, limit_bytes bigint, retention_days int)
language sql stable security definer set search_path = ''
as $$
  select p.plan, public.owner_storage_bytes(auth.uid()),
         public.storage_limit_bytes(p.plan), public.clip_retention_days(p.plan)
  from (select public.effective_plan(auth.uid()) as plan) p
  where auth.uid() is not null
$$;

revoke execute on function public.effective_plan(uuid) from public, anon, authenticated;
revoke execute on function public.apply_stripe_subscription(uuid, text, text, text, text, timestamptz, boolean) from public, anon, authenticated;
revoke execute on function public.node_storage_bytes(uuid) from public, anon, authenticated;
revoke execute on function public.owner_storage_bytes(uuid) from public, anon, authenticated;
revoke execute on function public.node_storage_full(uuid, bigint) from public, anon, authenticated;
revoke execute on function public.my_node_can_store(text) from public, anon;
revoke execute on function public.my_storage() from public, anon;
grant execute on function public.apply_stripe_subscription(uuid, text, text, text, text, timestamptz, boolean) to service_role;
grant execute on function public.node_storage_full(uuid, bigint) to service_role;
grant execute on function public.my_node_can_store(text) to authenticated;
grant execute on function public.my_storage() to authenticated;

-- (select …) so Postgres evaluates the check once per statement.
alter policy "node writes own prefix" on storage.objects
  with check (
    bucket_id in ('event-clips', 'snapshots')
    and split_part(name, '/', 1)::uuid = public.jwt_node_id()
    and case when bucket_id = 'event-clips'
      then (select public.my_node_can_store('event-clips'))
      else (select public.my_node_can_store('snapshots')) end
  );
alter policy "node updates own prefix" on storage.objects
  with check (
    bucket_id in ('event-clips', 'snapshots')
    and split_part(name, '/', 1)::uuid = public.jwt_node_id()
    and case when bucket_id = 'event-clips'
      then (select public.my_node_can_store('event-clips'))
      else (select public.my_node_can_store('snapshots')) end
  );
alter policy "node writes own timeline exports" on storage.objects
  with check (
    bucket_id = 'timeline-exports'
    and split_part(name, '/', 1)::uuid = public.jwt_node_id()
    and (select public.my_node_can_store('timeline-exports'))
  );
alter policy "node updates own timeline exports" on storage.objects
  with check (
    bucket_id = 'timeline-exports'
    and split_part(name, '/', 1)::uuid = public.jwt_node_id()
    and (select public.my_node_can_store('timeline-exports'))
  );

-- Per-file ceilings. The largest clip seen in production is 49 MB.
update storage.buckets set file_size_limit = 104857600,
  allowed_mime_types = array['video/mp4', 'image/jpeg'] where id = 'event-clips';
update storage.buckets set file_size_limit = 20971520 where id = 'snapshots';
update storage.buckets set file_size_limit = 524288000 where id = 'timeline-exports';
