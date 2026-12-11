-- SoundboardUF: kör hela filen i Supabase -> SQL Editor
create table games(
  id uuid primary key default gen_random_uuid(),
  room_code text unique not null,
  host_id uuid not null,
  status text not null default 'lobby' check (status in ('lobby','songs','playing','finished')),
  current_song_index int not null default 0,
  paused boolean not null default false,
  round int not null default 1,
  total int not null default 0,
  created_at timestamptz not null default now()
);
create table players(
  id uuid primary key default gen_random_uuid(),
  game_id uuid not null references games(id) on delete cascade,
  user_id uuid not null,
  n int not null,
  is_host boolean not null default false,
  submitted boolean not null default false,
  song_count int not null default 0,
  joined_at timestamptz not null default now(),
  unique(game_id,user_id), unique(game_id,n)
);
-- songs har medvetet INGEN koppling till spelare: ingen (inte ens host) kan se vem som skickade vad
create table songs(
  id uuid primary key default gen_random_uuid(),
  game_id uuid not null references games(id) on delete cascade,
  spotify_url text not null, title text not null, artist text not null,
  play_order int
);
alter table games enable row level security;
alter table players enable row level security;
alter table songs enable row level security; -- inga policies = ingen direktåtkomst, bara via funktionerna nedan

create function is_member(gid uuid) returns boolean language sql security definer stable set search_path=public as
$$ select exists(select 1 from players where game_id=gid and user_id=auth.uid()) $$;
create policy "medlemmar ser spelet" on games for select to authenticated using (is_member(id));
create policy "medlemmar ser spelare" on players for select to authenticated using (is_member(game_id));

create function host_game(p_code text) returns games language plpgsql security definer set search_path=public as $$
declare g games;
begin
  select * into g from games where room_code=upper(p_code) and host_id=auth.uid() for update;
  if not found then raise exception 'not_host'; end if;
  return g;
end $$;

create function create_game() returns text language plpgsql security definer set search_path=public as $$
declare c text; gid uuid; i int:=0; ab text:='ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
begin
  if auth.uid() is null then raise exception 'auth'; end if;
  loop
    c:=''; for k in 1..5 loop c:=c||substr(ab,1+floor(random()*length(ab))::int,1); end loop;
    begin
      insert into games(room_code,host_id) values(c,auth.uid()) returning id into gid; exit;
    exception when unique_violation then i:=i+1; if i>20 then raise exception 'code'; end if;
    end;
  end loop;
  insert into players(game_id,user_id,n,is_host) values(gid,auth.uid(),1,true);
  return c;
end $$;

create function join_game(p_code text) returns void language plpgsql security definer set search_path=public as $$
declare g games;
begin
  select * into g from games where room_code=upper(p_code) for update;
  if not found then raise exception 'not_found'; end if;
  if exists(select 1 from players where game_id=g.id and user_id=auth.uid()) then return; end if;
  if g.status<>'lobby' then raise exception 'started'; end if;
  insert into players(game_id,user_id,n) select g.id,auth.uid(),coalesce(max(n),0)+1 from players where game_id=g.id;
end $$;

create function start_songs(p_code text) returns void language plpgsql security definer set search_path=public as $$
declare g games;
begin
  g:=host_game(p_code);
  if g.status<>'lobby' then raise exception 'state'; end if;
  update games set status='songs' where id=g.id;
end $$;

create function submit_songs(p_code text, p_songs jsonb) returns void language plpgsql security definer set search_path=public as $$
declare g games; s jsonb; pl players;
begin
  select * into g from games where room_code=upper(p_code);
  select * into pl from players where game_id=g.id and user_id=auth.uid() for update;
  if not found or g.status<>'songs' or pl.submitted then raise exception 'state'; end if;
  if jsonb_typeof(p_songs)<>'array' or jsonb_array_length(p_songs)<>5 then raise exception 'five'; end if;
  for s in select * from jsonb_array_elements(p_songs) loop
    if coalesce(s->>'url','') !~* '^https?://open\.spotify\.com/(intl-[a-z-]+/)?track/[A-Za-z0-9]{10,}'
       or length(btrim(coalesce(s->>'title','')))=0 or length(btrim(coalesce(s->>'artist','')))=0 then
      raise exception 'invalid_link';
    end if;
    insert into songs(game_id,spotify_url,title,artist)
      values(g.id,s->>'url',left(btrim(s->>'title'),120),left(btrim(s->>'artist'),120));
  end loop;
  update players set submitted=true, song_count=5 where id=pl.id;
end $$;

-- Slumpning sker här, på servern. Används både vid start och vid SPELA IGEN.
create function start_game(p_code text) returns void language plpgsql security definer set search_path=public as $$
declare g games; n int;
begin
  g:=host_game(p_code);
  if g.status not in ('songs','finished') then raise exception 'state'; end if;
  if exists(select 1 from players where game_id=g.id and not submitted) then raise exception 'not_ready'; end if;
  update songs s set play_order=r.rn
    from (select id, row_number() over(order by random())-1 as rn from songs where game_id=g.id) r
    where s.id=r.id;
  select count(*) into n from songs where game_id=g.id;
  update games set status='playing', current_song_index=0, paused=false, total=n,
    round=round+(case when g.status='finished' then 1 else 0 end) where id=g.id;
end $$;

create function control(p_code text, p_action text) returns void language plpgsql security definer set search_path=public as $$
declare g games;
begin
  g:=host_game(p_code);
  if g.status<>'playing' then raise exception 'state'; end if;
  if p_action='next' then
    if g.current_song_index+1>=g.total then update games set status='finished' where id=g.id;
    else update games set current_song_index=current_song_index+1, paused=false where id=g.id; end if;
  elsif p_action='prev' then update games set current_song_index=greatest(current_song_index-1,0), paused=false where id=g.id;
  elsif p_action='pause' then update games set paused=not paused where id=g.id;
  elsif p_action='end' then update games set status='finished' where id=g.id;
  end if;
end $$;

-- Spelare får bara se NUVARANDE låt, aldrig kommande ordning.
create function current_song(p_code text) returns table(title text, artist text, spotify_url text)
language plpgsql security definer stable set search_path=public as $$
begin
  return query select s.title, s.artist, s.spotify_url from games g
    join songs s on s.game_id=g.id and s.play_order=g.current_song_index
    where g.room_code=upper(p_code) and g.status='playing' and is_member(g.id);
end $$;

-- Resultatlistan lämnas ut först när spelet är slut, och bara de låtar som hunnit spelas.
create function results(p_code text) returns table(pos int, title text, artist text, spotify_url text)
language plpgsql security definer stable set search_path=public as $$
begin
  return query select s.play_order+1, s.title, s.artist, s.spotify_url from games g
    join songs s on s.game_id=g.id and s.play_order<=g.current_song_index
    where g.room_code=upper(p_code) and g.status='finished' and is_member(g.id)
    order by s.play_order;
end $$;

revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function is_member(uuid), create_game(), join_game(text), start_songs(text), submit_songs(text,jsonb),
  start_game(text), control(text,text), current_song(text), results(text) to authenticated;

alter publication supabase_realtime add table games, players;
