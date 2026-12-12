-- Run once in a dedicated Supabase project. Safe to rerun for this version.
begin;
create schema if not exists fmb_private;
revoke all on schema fmb_private from public, anon, authenticated;
create table if not exists fmb_private.queue (
 token text primary key, nickname text not null, joined timestamptz not null, seen timestamptz not null
);
create table if not exists fmb_private.matches (
 id uuid primary key default gen_random_uuid(), a text not null, b text not null,
 aname text not null, bname text not null, starts timestamptz not null, questions jsonb not null,
 check(a<>b)
);
create index if not exists fmb_a on fmb_private.matches(a);
create index if not exists fmb_b on fmb_private.matches(b);
create index if not exists fmb_starts on fmb_private.matches(starts);
create table if not exists fmb_private.answers (
 match_id uuid references fmb_private.matches(id) on delete cascade,
 token text not null, round int not null check(round between 1 and 10), answer int not null,
 primary key(match_id,token,round)
);
alter table fmb_private.queue enable row level security;
alter table fmb_private.matches enable row level security;
alter table fmb_private.answers enable row level security;
revoke all on all tables in schema fmb_private from public, anon, authenticated;
create or replace function fmb_private.make_questions() returns jsonb
language plpgsql set search_path='' as $$
declare qs jsonb:='[]'; x int; y int; z int; op text; n int; opts int[]; txt text; used text[]:='{}'; arr jsonb;
begin
 while jsonb_array_length(qs)<10 loop
  case floor(random()*4)::int
   when 0 then x:=4+floor(random()*32)::int; y:=3+floor(random()*23)::int; z:=x+y; op:='+';
   when 1 then x:=12+floor(random()*49)::int; y:=2+floor(random()*(x-1))::int; z:=x-y; op:='−';
   when 2 then x:=2+floor(random()*11)::int; y:=2+floor(random()*11)::int; z:=x*y; op:='×';
   else y:=2+floor(random()*11)::int; z:=2+floor(random()*11)::int; x:=y*z; op:='÷';
  end case;
  txt:=x||' '||op||' '||y||' = ?'; if txt=any(used) then continue; end if;
  used:=array_append(used,txt); opts:=array[z];
  while cardinality(opts)<4 loop n:=greatest(0,z+floor(random()*21)::int-10); if not(n=any(opts)) then opts:=array_append(opts,n); end if; end loop;
  select jsonb_agg(v order by random()) into arr from unnest(opts) as u(v);
  qs:=qs||jsonb_build_array(jsonb_build_object('text',txt,'answer',z,'options',arr));
 end loop; return qs;
end $$;
revoke all on function fmb_private.make_questions() from public, anon, authenticated;
create or replace function public.fmb_play(p_action text,p_token text,p_name text default 'Player',p_round int default null,p_answer int default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
 m fmb_private.matches%rowtype; q fmb_private.queue%rowtype; other_q fmb_private.queue%rowtype;
 t timestamptz; nm text; elapsed bigint; r int; phase text; until_ms bigint; now_ms bigint; completed int;
 question jsonb; myanswer int; otheranswer int; mine int; theirs int; other_token text; myname text; othername text;
begin
 if p_token is null or p_token !~ '^[0-9a-f]{64}$' or p_action is null or p_action not in ('join','status','answer','cancel') then
  raise exception 'Invalid request'; end if;
 if p_action in ('join','cancel') then perform pg_advisory_xact_lock(72481421); end if;
 t:=clock_timestamp();
 select * into m from fmb_private.matches where a=p_token or b=p_token limit 1;
 if p_action='cancel' then delete from fmb_private.queue where token=p_token; return jsonb_build_object('state','cancelled'); end if;
 if m.id is null and p_action='join' then
  delete from fmb_private.queue where seen<t-interval '15 seconds';
  delete from fmb_private.matches where starts<t-interval '1 day';
  nm:=left(regexp_replace(coalesce(p_name,'Player'),'[[:cntrl:]]','','g'),24); if btrim(nm)='' then nm:='Player'; end if;
  insert into fmb_private.queue(token,nickname,joined,seen) values(p_token,nm,t,t)
    on conflict(token) do update set seen=excluded.seen;
  select * into q from fmb_private.queue where token=p_token;
  select * into other_q from fmb_private.queue where token<>p_token and seen>=t-interval '10 seconds' and joined>t-interval '10 seconds' order by joined limit 1;
  if other_q.token is not null then
   insert into fmb_private.matches(a,b,aname,bname,starts,questions) values(other_q.token,p_token,other_q.nickname,q.nickname,t+interval '4 seconds',fmb_private.make_questions()) returning * into m;
   delete from fmb_private.queue where token in (p_token,other_q.token);
  elsif q.joined<=t-interval '10 seconds' then
   delete from fmb_private.queue where token=p_token; return jsonb_build_object('state','bot');
  else return jsonb_build_object('state','waiting'); end if;
 end if;
 if m.id is null then return jsonb_build_object('state','missing'); end if;
 if m.a=p_token then myname:=m.aname; othername:=m.bname; other_token:=m.b; else myname:=m.bname; othername:=m.aname; other_token:=m.a; end if;
 -- Serialize answer submissions for a match and re-check the authoritative clock.
 if p_action='answer' then perform pg_advisory_xact_lock(hashtextextended(m.id::text,72481422)); end if;
 t:=clock_timestamp(); now_ms:=floor(extract(epoch from t)*1000)::bigint;
 elapsed:=floor(extract(epoch from (t-m.starts))*1000)::bigint;
 if elapsed<0 then phase:='ready'; r:=0; completed:=0; until_ms:=floor(extract(epoch from m.starts)*1000)::bigint;
 elsif elapsed>=65000 then phase:='finished'; r:=10; completed:=10; until_ms:=now_ms;
 else r:=(elapsed/6500)::int+1; question:=m.questions->(r-1);
  if elapsed%6500<5000 then phase:='question'; completed:=r-1; until_ms:=floor(extract(epoch from m.starts)*1000)::bigint+(r-1)*6500+5000;
  else phase:='reveal'; completed:=r; until_ms:=floor(extract(epoch from m.starts)*1000)::bigint+r*6500; end if;
 end if;
 if p_action='answer' and phase='question' and p_round=r and p_answer is not null and (question->'options') @> jsonb_build_array(p_answer) then
  insert into fmb_private.answers(match_id,token,round,answer) values(m.id,p_token,r,p_answer) on conflict do nothing;
 end if;
 select count(*) filter(where a.token=p_token and a.answer=(m.questions->(a.round-1)->>'answer')::int)*10,
 count(*) filter(where a.token=other_token and a.answer=(m.questions->(a.round-1)->>'answer')::int)*10
 into mine,theirs from fmb_private.answers a where a.match_id=m.id and a.round<=completed;
 if r>0 and phase<>'finished' then
  select a.answer into myanswer from fmb_private.answers a where a.match_id=m.id and a.token=p_token and a.round=r;
  select a.answer into otheranswer from fmb_private.answers a where a.match_id=m.id and a.token=other_token and a.round=r;
 end if;
 return jsonb_build_object('state',phase,'now',now_ms,'until',until_ms,'round',r,'my_name',myname,'other_name',othername,
  'my_score',mine,'other_score',theirs,'question',question->>'text','options',question->'options',
  'my_locked',myanswer is not null,'other_locked',otheranswer is not null,'my_answer',myanswer,
  'other_answer',case when phase='reveal' then otheranswer else null end,
  'correct',case when phase='reveal' then (question->>'answer')::int else null end);
end $$;
revoke all on function public.fmb_play(text,text,text,int,int) from public, anon, authenticated;
grant execute on function public.fmb_play(text,text,text,int,int) to anon, authenticated;
commit;
