-- Washed Delts Casino: playoff seeds for the bracket upset bonus
-- Run after migrate_bracket.sql. Paste into Supabase > SQL Editor and press Run.
-- A correct pick scores its round points plus the winner's seed, so the commish
-- confirms the seeds against Sleeper's bracket before opening picks.

alter table br_config add column if not exists seeds jsonb;   -- {"<roster id>": seed}

create or replace function br_seeds() returns json
language sql stable security definer set search_path = public as $$
  select coalesce(seeds, '{}'::jsonb)::json from br_config where id = 1 $$;

create or replace function admin_br_set_seeds(p_pin text, p_seeds jsonb) returns json
language plpgsql security definer set search_path = public as $$
declare k text; v jsonb;
begin
  if not _admin(p_pin) then return json_build_object('error', 'Wrong commish PIN'); end if;
  if jsonb_typeof(p_seeds) <> 'object' or (select count(*) from jsonb_object_keys(p_seeds)) = 0 then raise exception 'No seeds.'; end if;
  for k, v in select * from jsonb_each(p_seeds) loop
    if k !~ '^\d{1,3}$' or not exists (select 1 from teams where id = k::int)
       or jsonb_typeof(v) <> 'number' or v::text::numeric not between 1 and 20 then
      raise exception 'Seeds should be whole numbers from 1 up.';
    end if;
  end loop;
  if (select count(distinct value) from jsonb_each(p_seeds)) <> (select count(*) from jsonb_object_keys(p_seeds)) then
    raise exception 'Two teams have the same seed.';
  end if;
  update br_config set seeds = p_seeds where id = 1;
  return json_build_object('ok', true);
end $$;

grant execute on function br_seeds(), admin_br_set_seeds(text, jsonb) to anon, authenticated;

notify pgrst, 'reload schema';
