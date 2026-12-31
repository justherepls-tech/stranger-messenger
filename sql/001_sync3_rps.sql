-- เกมเป่ายิ้งฉุบ: เพิ่มตาราง rps และฟังก์ชัน sync3
-- ไม่แก้ sync, sync2, players, messages, reports เว็บตัวเก่าจึงทำงานเหมือนเดิม
-- วิธีใช้: วางทั้งไฟล์ใน Supabase > SQL Editor แล้วกด Run (รันซ้ำได้)
-- วิธีถอน: drop function public.sync3(uuid,text,jsonb); drop table public.rps;
--          (หน้าเว็บจะกลับไปใช้ sync2 และซ่อนปุ่มเกมเอง)

begin;

-- หนึ่งแถวต่อผู้เล่นหนึ่งคน ใช้เฉพาะคนที่เปิดเว็บรุ่นที่มีเกม
create table if not exists public.rps(
  token uuid primary key,
  room  uuid not null,
  round int  not null default 1,
  move  text check (move in ('rock','paper','scissors')),
  win   int  not null default 0,
  lose  int  not null default 0,
  draw  int  not null default 0,
  last  jsonb
);
create index if not exists rps_room_idx on public.rps(room);

-- อ่านและเขียนได้ผ่าน sync3 เท่านั้น
alter table public.rps enable row level security;
revoke all on public.rps from public, anon, authenticated;

create or replace function public.sync3(p_token uuid, p_action text, p jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare s jsonb; r uuid; mine rps; other rps; res text;
begin
  -- sync2 เรียก sync ซึ่งล็อก pg_advisory_xact_lock(1) จนจบ transaction
  -- โค้ดด้านล่างจึงไม่มีทางทำงานซ้อนกันสองคน
  s := sync2(p_token, case when p_action='rps' then 'poll' else p_action end, p);
  if s->>'state' is distinct from 'chat' then return s; end if;
  r := (s->>'room')::uuid;

  insert into rps(token,room) values(p_token,r) on conflict(token) do nothing;
  -- เปลี่ยนห้อง = เริ่มเกมใหม่
  update rps set room=r, round=1, move=null, win=0, lose=0, draw=0, last=null
    where token=p_token and room<>r;

  -- แถวของอีกฝ่ายมีอยู่ในห้องนี้ แปลว่าเขาใช้เว็บรุ่นที่มีเกม
  select g.* into other from rps g join players o on o.token=g.token
    where g.room=r and o.room=r and g.token<>p_token;

  -- ตรวจห้องและรอบ กันการกดที่ค้างมาจากห้องหรือรอบก่อน
  if p_action='rps' and other.token is not null and p->>'room'=r::text
     and p->>'move' in ('rock','paper','scissors') then
    update rps set move=p->>'move'
      where token=p_token and move is null and round::text=p->>'round';
  end if;
  select * into mine from rps where token=p_token;

  if mine.move is not null and other.move is not null then
    res := case
      when mine.move=other.move then 'draw'
      when (mine.move,other.move) in (('rock','scissors'),('scissors','paper'),('paper','rock')) then 'win'
      else 'lose' end;
    update rps set round=round+1, move=null,
        win=win+(res='win')::int, lose=lose+(res='lose')::int, draw=draw+(res='draw')::int,
        last=jsonb_build_object('round',round,'me',mine.move,'peer',other.move,'result',res)
      where token=p_token returning * into mine;
    update rps set round=round+1, move=null,
        win=win+(res='lose')::int, lose=lose+(res='win')::int, draw=draw+(res='draw')::int,
        last=jsonb_build_object('round',round,'me',other.move,'peer',mine.last->>'me',
          'result',case res when 'win' then 'lose' when 'lose' then 'win' else 'draw' end)
      where token=other.token returning * into other;
  end if;

  -- บอกแค่ว่าอีกฝ่ายออกแล้วหรือยัง ไม่บอกว่าออกอะไร จนกว่าจะออกครบสองคน
  return s || jsonb_build_object('game',jsonb_build_object(
    'ready', other.token is not null,
    'round', mine.round, 'mine', mine.move, 'peerMoved', other.move is not null,
    'win', mine.win, 'lose', mine.lose, 'draw', mine.draw, 'last', mine.last));
end $function$;

revoke all on function public.sync3(uuid,text,jsonb) from public;
grant execute on function public.sync3(uuid,text,jsonb) to anon, authenticated, service_role;

notify pgrst, 'reload schema';

commit;
