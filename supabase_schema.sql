-- ============================================================
-- POS Quán Ăn: lưu dữ liệu trên Supabase, tách khỏi phần mềm
-- Chạy một lần trong Supabase > SQL Editor > New query > Run.
-- Chạy lại nhiều lần vẫn an toàn.
--
-- Cách hoạt động:
--  * Mọi dữ liệu quán nằm trong bảng pos_records (mỗi dòng là một món,
--    một đơn, một ca chấm công...). Phần mềm chỉ là file giao diện.
--    Cập nhật phần mềm thì dữ liệu cũ vẫn nguyên.
--  * Bảng bật RLS và KHÔNG có policy nào, nên khóa publishable
--    (anon) không đọc hay ghi trực tiếp vào bảng được.
--  * Phần mềm chỉ gọi hai hàm bên dưới. Hàm yêu cầu "mã quán"
--    (store_key) dài từ 24 ký tự, ai không có mã thì không thấy gì.
-- ============================================================

create table if not exists public.pos_records (
  store_key  text        not null,
  kind       text        not null,
  rid        text        not null,
  data       jsonb       not null default '{}'::jsonb,
  deleted    boolean     not null default false,
  device     text,
  updated_at timestamptz not null default clock_timestamp(),
  primary key (store_key, kind, rid)
);

create index if not exists pos_records_sync_idx
  on public.pos_records (store_key, updated_at);

alter table public.pos_records enable row level security;
-- Cố ý không tạo policy: chặn truy cập trực tiếp bằng khóa anon.
revoke all on public.pos_records from anon, authenticated;

-- Lấy các dòng đổi từ thời điểm p_since (null = lấy tất cả).
create or replace function public.pos_pull(
  p_key   text,
  p_since timestamptz default null,
  p_limit int         default 1000
)
returns table (kind text, rid text, data jsonb, deleted boolean, updated_at timestamptz)
language sql
security definer
set search_path = public
stable
as $$
  select r.kind, r.rid, r.data, r.deleted, r.updated_at
  from public.pos_records r
  where length(p_key) >= 24
    and r.store_key = p_key
    and (p_since is null or r.updated_at >= p_since)
  order by r.updated_at, r.kind, r.rid
  limit least(greatest(coalesce(p_limit, 1000), 1), 2000)
$$;

-- Ghi (thêm mới hoặc cập nhật) một nhóm dòng. Dòng xóa chỉ đánh dấu deleted.
create or replace function public.pos_push(
  p_key    text,
  p_device text,
  p_rows   jsonb
)
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  n int;
begin
  if length(coalesce(p_key, '')) < 24 then
    raise exception 'Mã quán quá ngắn (cần từ 24 ký tự)';
  end if;
  if jsonb_typeof(p_rows) is distinct from 'array' then
    raise exception 'p_rows phải là mảng JSON';
  end if;
  if jsonb_array_length(p_rows) > 500 then
    raise exception 'Mỗi lần ghi tối đa 500 dòng';
  end if;

  insert into public.pos_records as t (store_key, kind, rid, data, deleted, device)
  select p_key,
         x->>'kind',
         x->>'rid',
         coalesce(x->'data', '{}'::jsonb),
         coalesce((x->>'deleted')::boolean, false),
         p_device
  from jsonb_array_elements(p_rows) as x
  where coalesce(x->>'kind', '') <> '' and coalesce(x->>'rid', '') <> ''
  on conflict (store_key, kind, rid) do update
    set data       = excluded.data,
        deleted    = excluded.deleted,
        device     = excluded.device,
        updated_at = clock_timestamp();

  get diagnostics n = row_count;
  return n;
end
$$;

revoke all on function public.pos_pull(text, timestamptz, int) from public;
revoke all on function public.pos_push(text, text, jsonb)       from public;
grant execute on function public.pos_pull(text, timestamptz, int) to anon, authenticated;
grant execute on function public.pos_push(text, text, jsonb)       to anon, authenticated;
