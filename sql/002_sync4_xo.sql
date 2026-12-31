-- เกม XO หมากหาย: เพิ่มตาราง xo, xo_here และฟังก์ชัน sync4 (ต้องรัน 001_sync3_rps.sql ก่อน)
-- ไม่แก้ sync, sync2, sync3 หรือตารางเดิม เว็บรุ่นเก่าจึงทำงานเหมือนเดิม
-- วิธีใช้: วางทั้งไฟล์ใน Supabase > SQL Editor แล้วกด Run (รันซ้ำได้)
-- วิธีถอน: drop function public.sync4(uuid,text,jsonb); drop function public.xo_put(uuid,int,boolean);
--          drop table public.xo, public.xo_here;
--          (หน้าเว็บจะกลับไปใช้ sync3 และซ่อนปุ่ม XO เอง)

begin;

-- หนึ่งแถวต่อหนึ่งห้อง ช่องบนกระดานคือ 0-8 ไล่จากซ้ายไปขวา บนลงล่าง
create table if not exists public.xo(
  room    uuid primary key,
  p1      uuid not null,                 -- ได้ X
  p2      uuid not null,                 -- ได้ O
  status  text not null check (status in ('invite','play','over','none')),
  asker   uuid,                          -- คนที่กดชวน
  round   int  not null default 0,
  turn    uuid,
  turn_at timestamptz,
  m1      int[] not null default '{}',   -- หมากของ p1 เรียงจากเก่าไปใหม่
  m2      int[] not null default '{}',
  win1    int  not null default 0,
  win2    int  not null default 0,
  winner  uuid,
  line    int[],
  auto    boolean not null default false -- ตาล่าสุดระบบสุ่มวางให้เพราะหมดเวลา
);

-- ใครใช้เว็บรุ่นที่มี XO อยู่ในห้องไหน
create table if not exists public.xo_here(token uuid primary key, room uuid not null);

alter table public.xo enable row level security;
alter table public.xo_here enable row level security;
revoke all on public.xo, public.xo_here from public, anon, authenticated;

-- วางหมากให้คนที่ถึงตา แล้วตัดสินผล (เรียกจาก sync4 เท่านั้น)
create or replace function public.xo_put(p_room uuid, p_cell int, p_auto boolean)
returns void
language plpgsql
set search_path to 'public', 'pg_temp'
as $function$
declare g xo; m int[]; l int[]; hit int[];
begin
  select * into g from xo where room=p_room;
  if g.status<>'play' or p_cell is null or p_cell not between 0 and 8 or p_cell=any(g.m1||g.m2) then return; end if;
  m := (case when g.turn=g.p1 then g.m1 else g.m2 end)||p_cell;
  if cardinality(m)>3 then m := m[2:]; end if;   -- ตัวที่ 4 ทำให้ตัวเก่าสุดหาย
  foreach l slice 1 in array array[[0,1,2],[3,4,5],[6,7,8],[0,3,6],[1,4,7],[2,5,8],[0,4,8],[2,4,6]] loop
    if m @> l then hit := l; end if;
  end loop;
  update xo set
    m1 = case when g.turn=g.p1 then m else m1 end,
    m2 = case when g.turn=g.p2 then m else m2 end,
    auto = p_auto, turn_at = clock_timestamp(),
    turn = case when g.turn=g.p1 then g.p2 else g.p1 end,
    status = case when hit is null then 'play' else 'over' end,
    line = hit,
    winner = case when hit is null then null else g.turn end,
    win1 = win1+(hit is not null and g.turn=g.p1)::int,
    win2 = win2+(hit is not null and g.turn=g.p2)::int
  where room=p_room;
end $function$;
revoke all on function public.xo_put(uuid,int,boolean) from public, anon, authenticated;

create or replace function public.sync4(p_token uuid, p_action text, p jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare s jsonb; r uuid; peer uuid; g xo; what text; secs constant int := 15;
begin
  -- sync ที่อยู่ชั้นในสุดล็อกไว้จนจบ transaction โค้ดด้านล่างจึงไม่ทำงานซ้อนกันสองคน
  s := sync3(p_token, case when p_action='xo' then 'poll' else p_action end, p);
  if s->>'state' is distinct from 'chat' then return s; end if;
  r := (s->>'room')::uuid;

  insert into xo_here(token,room) values(p_token,r)
    on conflict(token) do update set room=excluded.room where xo_here.room<>excluded.room;
  -- อีกฝ่ายต้องอยู่ในห้องเดียวกัน ใช้เว็บรุ่นที่มี XO และยังออนไลน์
  select h.token into peer from xo_here h join players o on o.token=h.token
    where h.room=r and o.room=r and h.token<>p_token and o.seen>now()-interval '20 seconds';
  select * into g from xo where room=r;

  if peer is not null then
    -- หมดเวลา: สุ่มวางให้คนที่ถึงตา
    if g.status='play' and g.turn_at<clock_timestamp()-make_interval(secs=>secs) then
      perform xo_put(r,(select c from generate_series(0,8) c where c<>all(g.m1||g.m2) order by random() limit 1),true);
      select * into g from xo where room=r;
    end if;

    if p_action='xo' and p->>'room'=r::text then
      what := p->>'do';
      -- ชวนพร้อมกันสองฝั่ง = ตกลงเล่น
      if what='invite' and g.status='invite' and g.asker<>p_token then what := 'accept'; end if;
      if what='invite' and coalesce(g.status,'none') in ('none','over') then
        insert into xo(room,p1,p2,status,asker) values(r,p_token,peer,'invite',p_token)
          on conflict(room) do update set status='invite', asker=p_token;
      elsif what='decline' and g.status='invite' then
        update xo set status='none' where room=r;
      elsif what='accept' and g.status='invite' and g.asker<>p_token then
        -- ตาแรกคนถูกชวนได้เริ่ม ตาต่อไปคนแพ้ได้เริ่ม
        update xo set status='play', round=round+1, m1='{}', m2='{}', line=null, auto=false,
          turn=case when winner is null then p_token when winner=p1 then p2 else p1 end,
          winner=null, turn_at=clock_timestamp() where room=r;
      elsif what='move' and g.status='play' and g.turn=p_token
        and p->>'round'=g.round::text and p->>'cell' ~ '^[0-8]$' then
        perform xo_put(r,(p->>'cell')::int,false);
      end if;
      select * into g from xo where room=r;
    end if;
  end if;

  return s || jsonb_build_object('xo',jsonb_build_object(
    'ready', peer is not null,
    'status', coalesce(g.status,'none'),
    'byMe', coalesce(g.asker=p_token,false),
    'round', coalesce(g.round,0),
    'sym', case when g.p2=p_token then 'O' else 'X' end,
    'mine', to_jsonb(coalesce(case when g.p1=p_token then g.m1 else g.m2 end,'{}')),
    'peer', to_jsonb(coalesce(case when g.p1=p_token then g.m2 else g.m1 end,'{}')),
    'myTurn', coalesce(g.status='play' and g.turn=p_token,false),
    'left', greatest(0,secs-extract(epoch from clock_timestamp()-g.turn_at)),
    'secs', secs,
    'won', g.winner=p_token,
    'line', to_jsonb(g.line),
    'auto', coalesce(g.auto,false),
    'win', coalesce(case when g.p1=p_token then g.win1 else g.win2 end,0),
    'lose', coalesce(case when g.p1=p_token then g.win2 else g.win1 end,0)));
end $function$;

revoke all on function public.sync4(uuid,text,jsonb) from public;
grant execute on function public.sync4(uuid,text,jsonb) to anon, authenticated, service_role;

notify pgrst, 'reload schema';

commit;
