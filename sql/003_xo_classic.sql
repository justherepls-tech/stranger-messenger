-- เปลี่ยน XO เป็นกติกาปกติ: หมากไม่หาย เต็มกระดานแล้วไม่มีใครเรียงได้ = เสมอ
-- (ต้องรัน 002_sync4_xo.sql ก่อน) แก้เฉพาะ xo_put ซึ่งมีแต่เกม XO ที่ใช้
-- วิธีใช้: วางทั้งไฟล์ใน Supabase > SQL Editor แล้วกด Run (รันซ้ำได้)

create or replace function public.xo_put(p_room uuid, p_cell int, p_auto boolean)
returns void
language plpgsql
set search_path to 'public', 'pg_temp'
as $function$
declare g xo; m int[]; l int[]; hit int[]; done boolean;
begin
  select * into g from xo where room=p_room;
  if g.status<>'play' or p_cell is null or p_cell not between 0 and 8 or p_cell=any(g.m1||g.m2) then return; end if;
  m := (case when g.turn=g.p1 then g.m1 else g.m2 end)||p_cell;
  foreach l slice 1 in array array[[0,1,2],[3,4,5],[6,7,8],[0,3,6],[1,4,7],[2,5,8],[0,4,8],[2,4,6]] loop
    if m @> l then hit := l; end if;
  end loop;
  done := hit is not null or cardinality(g.m1||g.m2)>=8;  -- ตัวที่เพิ่งวางคือตัวที่ 9
  update xo set
    m1 = case when g.turn=g.p1 then m else m1 end,
    m2 = case when g.turn=g.p2 then m else m2 end,
    auto = p_auto, turn_at = clock_timestamp(),
    turn = case when g.turn=g.p1 then g.p2 else g.p1 end,
    status = case when done then 'over' else 'play' end,
    line = hit,
    winner = case when hit is null then null else g.turn end,  -- จบโดยไม่มีผู้ชนะ = เสมอ
    win1 = win1+(hit is not null and g.turn=g.p1)::int,
    win2 = win2+(hit is not null and g.turn=g.p2)::int
  where room=p_room;
end $function$;
revoke all on function public.xo_put(uuid,int,boolean) from public, anon, authenticated;
