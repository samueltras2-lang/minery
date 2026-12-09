begin;
create schema if not exists minery_learn;
create table if not exists minery_learn.user_data (
 user_id uuid primary key references auth.users(id) on delete cascade,
 progress jsonb not null default '[]'::jsonb check(jsonb_typeof(progress)='array'),
 tx jsonb not null default '[]'::jsonb check(jsonb_typeof(tx)='array'),
 updated_at timestamptz not null default now()
);
alter table minery_learn.user_data enable row level security;
revoke all on schema minery_learn from public,anon,authenticated;
revoke all on all tables in schema minery_learn from public,anon,authenticated;
grant usage on schema minery_learn to service_role;
grant select,insert,update on minery_learn.user_data to service_role;
create or replace function public.minery_learn_state(p_user uuid) returns jsonb
language sql security invoker set search_path='' as $$
 select coalesce((select jsonb_build_object('progress',d.progress,'tx',d.tx) from minery_learn.user_data d where d.user_id=p_user),jsonb_build_object('progress','[]'::jsonb,'tx','[]'::jsonb));
$$;
create or replace function public.minery_learn_save(p_user uuid,p_progress jsonb,p_tx jsonb) returns jsonb
language plpgsql security invoker set search_path='' as $$
begin
 if p_user is null then raise exception 'AUTH_REQUIRED' using errcode='28000'; end if;
 if jsonb_typeof(p_progress) is distinct from 'array' or jsonb_array_length(p_progress)>6 then raise exception 'INVALID_DATA' using errcode='22023'; end if;
 if jsonb_typeof(p_tx) is distinct from 'array' or jsonb_array_length(p_tx)>2000 or pg_column_size(p_tx)>600000 then raise exception 'INVALID_DATA' using errcode='22023'; end if;
 insert into minery_learn.user_data(user_id,progress,tx,updated_at) values(p_user,p_progress,p_tx,now())
 on conflict(user_id) do update set progress=excluded.progress,tx=excluded.tx,updated_at=now();
 return jsonb_build_object('ok',true);
end $$;
revoke all on function public.minery_learn_state(uuid) from public,anon,authenticated;
revoke all on function public.minery_learn_save(uuid,jsonb,jsonb) from public,anon,authenticated;
grant execute on function public.minery_learn_state(uuid) to service_role;
grant execute on function public.minery_learn_save(uuid,jsonb,jsonb) to service_role;
commit;
