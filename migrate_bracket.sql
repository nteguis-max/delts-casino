-- Washed Delts Casino: fantasy playoff bracket challenge
-- Paste into Supabase > SQL Editor and press Run.
-- Matchups, seeds and results come from Sleeper in the browser; this only stores picks.

create table if not exists br_config (
  id int primary key default 1 check (id = 1),
  open boolean not null default false,                                   -- commish opens picks once Sleeper sets the seeds
  lock_at timestamptz not null default '2026-12-17 20:15:00 America/New_York'  -- week 15 Thursday kickoff
);
insert into br_config(id) values (1) on conflict (id) do nothing;

create table if not exists br_entries (
  team_id int primary key references teams(id),
  picks jsonb not null default '{}'::jsonb,   -- {"<sleeper match id>": <roster id>}
  tiebreak int,                               -- guessed combined points in the championship game
  guesses jsonb not null default '{}'::jsonb, -- {"<sleeper match id>": guessed combined points}
  updated_at timestamptz not null default now() -- last save; the final tiebreaker (earlier wins)
);
alter table br_entries add column if not exists guesses jsonb not null default '{}'::jsonb;
alter table br_config enable row level security;
alter table br_entries enable row level security;
revoke all on br_config, br_entries from anon, authenticated;

-- everyone's status; picks stay hidden until lock so nobody can copy
create or replace function br_state() returns json
language sql stable security definer set search_path = public as $$
  select json_build_object(
    'open', c.open, 'lock_at', c.lock_at, 'locked', now() >= c.lock_at, 'now', now(),
    'entries', coalesce((select json_agg(json_build_object(
        'team_id', e.team_id, 'updated_at', e.updated_at,
        'picks', case when now() >= c.lock_at then e.picks end,
        'tiebreak', case when now() >= c.lock_at then e.tiebreak end,
        'guesses', case when now() >= c.lock_at then e.guesses end) order by e.team_id)
      from br_entries e), '[]'::json))
  from br_config c where c.id = 1 $$;

create or replace function br_mine(p_team int, p_pin text) returns json
language plpgsql security definer set search_path = public as $$
declare t teams; e br_entries;
begin
  t := _auth(p_team, p_pin); if t.id is null then return json_build_object('error', 'Wrong PIN'); end if;
  select * into e from br_entries where team_id = p_team;
  return json_build_object('picks', coalesce(e.picks, '{}'::jsonb), 'guesses', coalesce(e.guesses, '{}'::jsonb), 'tiebreak', e.tiebreak, 'updated_at', e.updated_at);
end $$;

drop function if exists br_save(int, text, jsonb, int);
-- p_tiebreak is the championship guess; p_guesses holds a combined-score guess for every game
create or replace function br_save(p_team int, p_pin text, p_picks jsonb, p_guesses jsonb, p_tiebreak int) returns json
language plpgsql security definer set search_path = public as $$
declare t teams; c br_config; k text; v jsonb;
begin
  t := _auth(p_team, p_pin); if t.id is null then return json_build_object('error', 'Wrong PIN'); end if;
  select * into c from br_config where id = 1;
  if now() >= c.lock_at then raise exception 'Brackets are locked. Games have started.'; end if;
  if not c.open then raise exception 'Bracket picks aren''t open yet. The commish opens them once Sleeper sets the seeds.'; end if;
  if jsonb_typeof(p_picks) <> 'object' then raise exception 'Bad picks.'; end if;
  if (select count(*) from jsonb_object_keys(p_picks)) > 20 then raise exception 'Too many picks.'; end if;
  for k, v in select * from jsonb_each(p_picks) loop
    if k !~ '^\d{1,3}$' or jsonb_typeof(v) <> 'number' or not exists (select 1 from teams where id = v::text::int) then
      raise exception 'Bad pick.';
    end if;
  end loop;
  if jsonb_typeof(p_guesses) <> 'object' or (select count(*) from jsonb_object_keys(p_guesses)) > 20 then raise exception 'Bad score guesses.'; end if;
  for k, v in select * from jsonb_each(p_guesses) loop
    if k !~ '^\d{1,3}$' or jsonb_typeof(v) <> 'number' or v::text::numeric < 0 or v::text::numeric > 600 then
      raise exception 'Score guesses should be combined points, like 245.';
    end if;
  end loop;
  if p_tiebreak is null or p_tiebreak < 0 or p_tiebreak > 600 then raise exception 'Guess the combined score of the championship game.'; end if;
  insert into br_entries(team_id, picks, guesses, tiebreak, updated_at) values (p_team, p_picks, p_guesses, p_tiebreak, now())
    on conflict (team_id) do update set picks = excluded.picks, guesses = excluded.guesses, tiebreak = excluded.tiebreak, updated_at = now();
  return json_build_object('ok', true, 'updated_at', now());
end $$;

create or replace function admin_br_set(p_pin text, p_open boolean, p_lock timestamptz) returns json
language plpgsql security definer set search_path = public as $$
begin
  if not _admin(p_pin) then return json_build_object('error', 'Wrong commish PIN'); end if;
  if p_lock is null then raise exception 'Pick a lock time.'; end if;
  update br_config set open = p_open, lock_at = p_lock where id = 1;
  return json_build_object('ok', true);
end $$;

grant execute on function br_state(), br_mine(int, text), br_save(int, text, jsonb, jsonb, int), admin_br_set(text, boolean, timestamptz) to anon, authenticated;

notify pgrst, 'reload schema';
