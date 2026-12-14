-- Washed Delts Casino: bracket finish -> draft slot selection
-- Run migrate_bracket.sql first. Paste this into Supabase > SQL Editor and press Run.
-- Once the final is done, the commish locks in the bracket finish. Then teams choose
-- their draft slot one at a time in that order (bracket winner first).

create table if not exists br_order (
  pick int primary key,                       -- 1 = chooses first
  team_id int not null unique references teams(id),
  slot int unique,                            -- draft slot they chose
  chosen_at timestamptz,
  chosen_by text                              -- 'team' or 'commish'
);
alter table br_order enable row level security;
revoke all on br_order from anon, authenticated;

create or replace function br_state() returns json
language sql stable security definer set search_path = public as $$
  select json_build_object(
    'open', c.open, 'lock_at', c.lock_at, 'locked', now() >= c.lock_at, 'now', now(),
    'entries', coalesce((select json_agg(json_build_object(
        'team_id', e.team_id, 'updated_at', e.updated_at,
        'picks', case when now() >= c.lock_at then e.picks end,
        'tiebreak', case when now() >= c.lock_at then e.tiebreak end,
        'guesses', case when now() >= c.lock_at then e.guesses end) order by e.team_id)
      from br_entries e), '[]'::json),
    'order', coalesce((select json_agg(json_build_object('pick', o.pick, 'team_id', o.team_id, 'slot', o.slot,
        'chosen_at', o.chosen_at, 'chosen_by', o.chosen_by) order by o.pick) from br_order o), '[]'::json))
  from br_config c where c.id = 1 $$;

-- whose turn it is: the earliest pick that hasn't chosen
create or replace function _br_on_clock() returns br_order language sql stable security definer set search_path = public as $$
  select * from br_order where slot is null order by pick limit 1 $$;

create or replace function _br_take(p_team int, p_slot int, p_by text) returns json
language plpgsql security definer set search_path = public as $$
declare o br_order; n int;
begin
  select count(*) into n from br_order;
  if n = 0 then raise exception 'The commish hasn''t locked in the draft order yet.'; end if;
  perform 1 from br_order for update;
  o := _br_on_clock();
  if o.pick is null then raise exception 'Every slot has been chosen.'; end if;
  if o.team_id <> p_team then raise exception 'It''s not your turn.'; end if;
  if p_slot is null or p_slot < 1 or p_slot > n then raise exception 'Pick a slot from 1 to %.', n; end if;
  if exists (select 1 from br_order where slot = p_slot) then raise exception 'Slot % is taken.', p_slot; end if;
  update br_order set slot = p_slot, chosen_at = now(), chosen_by = p_by where pick = o.pick;
  -- the last team gets the last open slot automatically
  if (select count(*) from br_order where slot is null) = 1 then
    update br_order set slot = (select s from generate_series(1, n) s where s not in (select slot from br_order where slot is not null)),
      chosen_at = now(), chosen_by = 'auto' where slot is null;
  end if;
  return json_build_object('ok', true);
end $$;

create or replace function br_choose_slot(p_team int, p_pin text, p_slot int) returns json
language plpgsql security definer set search_path = public as $$
declare t teams;
begin
  t := _auth(p_team, p_pin); if t.id is null then return json_build_object('error', 'Wrong PIN'); end if;
  return _br_take(p_team, p_slot, 'team');
end $$;

-- commish chooses for whoever is on the clock (someone holding things up)
create or replace function admin_br_choose_for(p_pin text, p_slot int) returns json
language plpgsql security definer set search_path = public as $$
declare o br_order;
begin
  if not _admin(p_pin) then return json_build_object('error', 'Wrong commish PIN'); end if;
  o := _br_on_clock(); if o.pick is null then raise exception 'Every slot has been chosen.'; end if;
  return _br_take(o.team_id, p_slot, 'commish');
end $$;

-- lock in the bracket finish as the order teams choose in; p_order is team ids, winner first
create or replace function admin_br_finalize(p_pin text, p_order int[]) returns json
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not _admin(p_pin) then return json_build_object('error', 'Wrong commish PIN'); end if;
  if now() < (select lock_at from br_config where id = 1) then raise exception 'Brackets haven''t locked yet.'; end if;
  if exists (select 1 from br_order where slot is not null) then raise exception 'Teams already started choosing. Clear the order first.'; end if;
  select count(*) into n from teams;
  if coalesce(array_length(p_order, 1), 0) <> n or (select count(distinct x) from unnest(p_order) x) <> n
     or exists (select 1 from unnest(p_order) x where x not in (select id from teams)) then
    raise exception 'The order has to list every team exactly once.';
  end if;
  delete from br_order where pick is not null;
  insert into br_order(pick, team_id) select i, p_order[i] from generate_series(1, n) i;
  return json_build_object('ok', true);
end $$;

create or replace function admin_br_clear(p_pin text) returns json
language plpgsql security definer set search_path = public as $$
begin
  if not _admin(p_pin) then return json_build_object('error', 'Wrong commish PIN'); end if;
  delete from br_order where pick is not null;
  return json_build_object('ok', true);
end $$;

grant execute on function br_state(), br_choose_slot(int, text, int), admin_br_choose_for(text, int),
  admin_br_finalize(text, int[]), admin_br_clear(text) to anon, authenticated;

notify pgrst, 'reload schema';
