-- ============================================================================
-- 聖誕注音交換禮物抽籤所（可重複使用多場次版）｜Supabase 免費雲端建置腳本
-- 特色：
--   1. 支援無限多場活動（主辦人隨時線上建立新場次、設定許願截止日期）
--   2. 參加者領取任務卡支援「專屬免密碼查詢連結」與「暱稱＋4 位數密碼」雙軌驗證
--   3. 許願截止時間一到自動抽籤（截止後第一次有人查詢時執行），主辦人也可手動提前抽
--   4. 主辦人專屬管理連結（忘記主辦人密碼也能進後台）
--   5. 許願截止 60 天後自動刪除該場資料
--   6. 防暴力破解：密碼錯太多次鎖 15 分鐘、限制字數與開局頻率
--   7. 啟用 RLS 嚴格防偷看 + 主辦人防暴雷（所有讀取皆透過安全 RPC 函式）
-- 使用方式：到 Supabase Dashboard -> SQL Editor -> 貼上全文並按 Run
-- ============================================================================

create extension if not exists pgcrypto;

-- 1. 多場次活動表
create table if not exists public.xmas_events (
  id uuid primary key default gen_random_uuid(),
  event_code text not null unique,
  title text not null,
  deadline_at timestamptz not null,
  event_password text not null,
  host_password text not null,
  status text not null default 'open' check (status in ('open', 'drawn', 'revealed')),
  created_at timestamptz not null default now()
);

-- 2. 參加者與願望表（含專屬免密碼查詢碼 claim_token 與 4 位數 pin_code）
create table if not exists public.xmas_participants (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.xmas_events(id) on delete cascade,
  nickname text not null,
  pin_code text not null check (pin_code ~ '^[0-9]{4}$'),
  claim_token text not null unique,
  gift_name text not null,
  zhuyin_hints jsonb not null,
  extra_hint text not null,
  assigned_to_id uuid references public.xmas_participants(id),
  created_at timestamptz not null default now(),
  unique (event_id, nickname)
);

-- 2b. 主辦人專屬管理連結的密鑰（舊活動為 null，主辦人用密碼登入後台時再產生）
alter table public.xmas_events add column if not exists host_token text unique;

-- 2c. 防暴力破解紀錄（只存「哪個活動／哪個人的密碼被打錯」與時間，不記 IP，1 天後自動刪除）
create table if not exists public.xmas_attempts (
  scope text not null,
  created_at timestamptz not null default now()
);
create index if not exists xmas_attempts_scope_time on public.xmas_attempts (scope, created_at);
alter table public.xmas_attempts enable row level security;

-- 3. 啟用 Row Level Security（完全禁止前端 anon 直接 SELECT / INSERT / UPDATE / DELETE）
alter table public.xmas_events enable row level security;
alter table public.xmas_participants enable row level security;

-- ============================================================================
-- 4. 安全 RPC 函式（SECURITY DEFINER）
-- ============================================================================

-- 4-00. 防暴力破解工具函式（只供其他函式呼叫）。以目標計數、不看 IP：IP 標頭可被偽造。
create or replace function public._recent_attempts(p_scope text, p_window interval)
returns int
language sql
security definer
set search_path = public
as $$
  select count(*)::int from public.xmas_attempts
  where scope = p_scope and created_at > now() - p_window;
$$;

create or replace function public._record_attempt(p_scope text)
returns void
language sql
security definer
set search_path = public
as $$
  delete from public.xmas_attempts where created_at < now() - interval '1 day';
  insert into public.xmas_attempts (scope) values (p_scope);
$$;

-- 密碼檢查＋鎖定：回傳 null 表示通過，否則回傳錯誤訊息（錯誤以回傳值表達，才不會被交易回滾而漏記失敗次數）
create or replace function public._password_guard(p_scope text, p_ok boolean, p_max int, p_wrong_msg text)
returns text
language plpgsql
security definer
set search_path = public
as $$
begin
  if public._recent_attempts(p_scope, interval '15 minutes') >= p_max then
    return '錯誤次數太多，請 15 分鐘後再試';
  end if;
  if p_ok then
    return null;
  end if;
  perform public._record_attempt(p_scope);
  return p_wrong_msg;
end;
$$;

-- 4-0. 內部抽籤：隨機排成一圈，每人送給下一位（不會抽到自己）。只供其他函式呼叫。
create or replace function public._draw_event(p_event_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ids uuid[];
  v_len int;
  i int;
begin
  select array_agg(id order by random()) into v_ids
  from public.xmas_participants
  where event_id = p_event_id;

  v_len := coalesce(array_length(v_ids, 1), 0);
  if v_len < 3 then
    raise exception '至少需要 3 位參加者才能進行交換抽籤';
  end if;

  for i in 1..v_len loop
    update public.xmas_participants
    set assigned_to_id = v_ids[(i % v_len) + 1]
    where id = v_ids[i];
  end loop;

  update public.xmas_events set status = 'drawn' where id = p_event_id;
end;
$$;

-- 4-0b. 截止時間已過、仍未抽籤且滿 3 人 → 自動抽籤。有人查詢活動或領卡時先呼叫一次。
create or replace function public._auto_draw_if_due(p_event_code text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_event record;
  v_err text;
begin
  select * into v_event from public.xmas_events
  where event_code = upper(trim(p_event_code))
  for update;
  if v_event is null or v_event.status <> 'open' or now() <= v_event.deadline_at then
    return;
  end if;
  if (select count(*) from public.xmas_participants where event_id = v_event.id) < 3 then
    return;
  end if;
  perform public._draw_event(v_event.id);
end;
$$;

-- 4-0c. 刪除許願截止超過 60 天的活動（參加者資料一併刪除）。每次有人開新局時執行。
create or replace function public._purge_old_events()
returns void
language sql
security definer
set search_path = public
as $$
  delete from public.xmas_events where deadline_at < now() - interval '60 days';
$$;

-- 4-1. 主辦人建立新活動（自動產生唯一活動代碼 XMAS-XXXX）
create or replace function public.create_event(
  p_title text,
  p_deadline_at timestamptz,
  p_event_password text,
  p_host_password text
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_code text;
  v_host_token text := encode(gen_random_bytes(12), 'hex');
  v_chars text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  i int;
begin
  perform public._purge_old_events();
  if trim(coalesce(p_title, '')) = '' then
    raise exception '請輸入活動名稱';
  end if;
  if trim(coalesce(p_event_password, '')) = '' or trim(coalesce(p_host_password, '')) = '' then
    raise exception '請設定群組通關密碼與主辦人密碼';
  end if;
  if char_length(trim(p_title)) > 40
     or char_length(trim(p_event_password)) > 24
     or char_length(trim(p_host_password)) > 24 then
    raise exception '活動名稱或密碼超過字數上限';
  end if;
  if p_deadline_at > now() + interval '180 days' then
    raise exception '截止時間請設定在半年內';
  end if;
  if public._recent_attempts('create', interval '1 hour') >= 200 then
    raise exception '目前開局的人太多，請稍後再試';
  end if;
  perform public._record_attempt('create');

  loop
    v_code := 'XMAS-';
    for i in 1..4 loop
      v_code := v_code || substr(v_chars, floor(random() * length(v_chars) + 1)::int, 1);
    end loop;
    exit when not exists (select 1 from public.xmas_events where event_code = v_code);
  end loop;

  insert into public.xmas_events (event_code, title, deadline_at, event_password, host_password, host_token)
  values (v_code, trim(p_title), p_deadline_at, trim(p_event_password), trim(p_host_password), v_host_token);

  return jsonb_build_object(
    'event_code', v_code,
    'title', trim(p_title),
    'deadline_at', p_deadline_at,
    'host_token', v_host_token
  );
end;
$$;

-- 4-2. 驗證活動代碼與通關密碼
create or replace function public.verify_event_password(
  p_event_code text,
  p_password text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_event record;
  v_err text;
  v_count int;
begin
  perform public._auto_draw_if_due(p_event_code);
  select * into v_event from public.xmas_events where event_code = upper(trim(p_event_code));
  if v_event is null then
    raise exception '找不到這個活動代碼，請確認連結或代碼是否正確';
  end if;
  v_err := public._password_guard('event:' || v_event.id, trim(p_password) = v_event.event_password, 20, '活動密碼錯誤，請確認聊天室群組公告的密碼');
  if v_err is not null then
    return jsonb_build_object('error', v_err);
  end if;

  select count(*) into v_count from public.xmas_participants where event_id = v_event.id;
  return jsonb_build_object(
    'event_code', v_event.event_code,
    'title', v_event.title,
    'deadline_at', v_event.deadline_at,
    'status', v_event.status,
    'count', v_count
  );
end;
$$;

-- 4-3. 取得該場次已報名名單（僅回傳 id, nickname, created_at，完全隱藏禮物與提示）
create or replace function public.get_participant_names(
  p_event_code text,
  p_password text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_event record;
  v_err text;
begin
  select * into v_event from public.xmas_events where event_code = upper(trim(p_event_code));
  if v_event is null then
    raise exception '活動代碼或密碼錯誤';
  end if;
  v_err := public._password_guard('event:' || v_event.id, trim(p_password) = v_event.event_password, 20, '活動代碼或密碼錯誤');
  if v_err is not null then
    return jsonb_build_object('error', v_err);
  end if;
  return coalesce(
    (
      select jsonb_agg(
        jsonb_build_object('id', id, 'nickname', nickname, 'created_at', created_at)
        order by created_at asc
      )
      from public.xmas_participants
      where event_id = v_event.id
    ),
    '[]'::jsonb
  );
end;
$$;

-- 4-4. 參加者送出許願（自動產生唯一專屬查詢碼 claim_token 並回傳給本人保存）
create or replace function public.submit_wish(
  p_event_code text,
  p_password text,
  p_nickname text,
  p_pin text,
  p_gift text,
  p_zhuyin jsonb,
  p_extra_hint text
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_event record;
  v_err text;
  v_token text;
begin
  select * into v_event from public.xmas_events where event_code = upper(trim(p_event_code));
  if v_event is null then
    raise exception '活動代碼或密碼錯誤';
  end if;
  v_err := public._password_guard('event:' || v_event.id, trim(p_password) = v_event.event_password, 20, '活動代碼或密碼錯誤');
  if v_err is not null then
    return jsonb_build_object('error', v_err);
  end if;
  if v_event.status <> 'open' then
    raise exception '活動已經完成抽籤，無法再新增許願囉！';
  end if;
  if char_length(trim(coalesce(p_nickname, ''))) not between 1 and 20
     or trim(coalesce(p_pin, '')) !~ '^[0-9]{4}$'
     or char_length(trim(coalesce(p_gift, ''))) not between 1 and 30
     or char_length(coalesce(p_extra_hint, '')) > 120
     or jsonb_typeof(p_zhuyin) <> 'array'
     or jsonb_array_length(p_zhuyin) > 30
     or char_length(p_zhuyin::text) > 600 then
    raise exception '填寫內容格式不正確或超過字數上限';
  end if;
  if (select count(*) from public.xmas_participants where event_id = v_event.id) >= 100 then
    raise exception '這場活動已達 100 人上限';
  end if;
  if now() > v_event.deadline_at then
    raise exception '已超過許願截止時間，請聯絡主辦人調整截止日';
  end if;
  if exists (
    select 1 from public.xmas_participants
    where event_id = v_event.id and lower(nickname) = lower(trim(p_nickname))
  ) then
    raise exception '這個暱稱已經有人使用，請加上小區別（例如：小明A）';
  end if;

  loop
    v_token := encode(gen_random_bytes(8), 'hex');
    exit when not exists (select 1 from public.xmas_participants where claim_token = v_token);
  end loop;

  insert into public.xmas_participants (event_id, nickname, pin_code, claim_token, gift_name, zhuyin_hints, extra_hint)
  values (v_event.id, trim(p_nickname), trim(p_pin), v_token, trim(p_gift), p_zhuyin, trim(p_extra_hint));

  return jsonb_build_object('ok', true, 'claim_token', v_token);
end;
$$;

-- 4-5. 方式 A：參加者憑暱稱 + 4 位數 PIN 領取匿名任務卡
create or replace function public.get_my_assignment(
  p_event_code text,
  p_password text,
  p_nickname text,
  p_pin text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_event record;
  v_err text;
  v_me record;
  v_target record;
begin
  perform public._auto_draw_if_due(p_event_code);
  select * into v_event from public.xmas_events where event_code = upper(trim(p_event_code));
  if v_event is null then
    raise exception '活動代碼或密碼錯誤';
  end if;
  v_err := public._password_guard('event:' || v_event.id, trim(p_password) = v_event.event_password, 20, '活動代碼或密碼錯誤');
  if v_err is not null then
    return jsonb_build_object('error', v_err);
  end if;
  if v_event.status = 'open' then
    raise exception '還沒抽籤喔！許願截止時間一到就會自動抽籤';
  end if;

  select * into v_me from public.xmas_participants
  where event_id = v_event.id and lower(nickname) = lower(trim(p_nickname));
  if v_me is null then
    raise exception '找不到這個暱稱';
  end if;
  v_err := public._password_guard('pin:' || v_me.id, v_me.pin_code = trim(p_pin), 5, '個人 4 位數密碼錯誤，請再確認一次');
  if v_err is not null then
    return jsonb_build_object('error', v_err);
  end if;

  select zhuyin_hints, extra_hint into v_target
  from public.xmas_participants
  where id = v_me.assigned_to_id and event_id = v_event.id;

  if v_target is null then
    raise exception '配對資料異常，請通知主辦人';
  end if;

  return jsonb_build_object(
    'zhuyin_hints', v_target.zhuyin_hints,
    'extra_hint', v_target.extra_hint
  );
end;
$$;

-- 4-6. 方式 B：參加者透過專屬查詢連結（claim_token）免密碼領取匿名任務卡
create or replace function public.get_assignment_by_token(
  p_event_code text,
  p_claim_token text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_event record;
  v_err text;
  v_me record;
  v_target record;
begin
  perform public._auto_draw_if_due(p_event_code);
  select * into v_event from public.xmas_events where event_code = upper(trim(p_event_code));
  if v_event is null then
    raise exception '找不到這個活動代碼';
  end if;

  select * into v_me from public.xmas_participants
  where event_id = v_event.id and lower(claim_token) = lower(trim(p_claim_token));
  if v_me is null then
    raise exception '找不到這個專屬查詢連結／查詢碼，請確認是否複製完整';
  end if;

  if v_event.status = 'open' then
    return jsonb_build_object(
      'status', 'open',
      'event_title', v_event.title,
      'deadline_at', v_event.deadline_at,
      'deadline_passed', now() > v_event.deadline_at,
      'nickname', v_me.nickname
    );
  end if;

  select zhuyin_hints, extra_hint into v_target
  from public.xmas_participants
  where id = v_me.assigned_to_id and event_id = v_event.id;

  if v_target is null then
    raise exception '配對資料異常，請通知主辦人';
  end if;

  return jsonb_build_object(
    'status', v_event.status,
    'event_title', v_event.title,
    'deadline_at', v_event.deadline_at,
    'nickname', v_me.nickname,
    'zhuyin_hints', v_target.zhuyin_hints,
    'extra_hint', v_target.extra_hint
  );
end;
$$;

-- 4-7. 驗證主辦人密碼
create or replace function public.verify_host_password(
  p_event_code text,
  p_host_password text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_event record;
  v_err text;
begin
  perform public._auto_draw_if_due(p_event_code);
  select * into v_event from public.xmas_events where event_code = upper(trim(p_event_code));
  if v_event is null then
    raise exception '找不到這個活動代碼';
  end if;
  v_err := public._password_guard('host:' || v_event.id, trim(p_host_password) = v_event.host_password, 5, '主辦人密碼錯誤');
  if v_err is not null then
    return jsonb_build_object('error', v_err);
  end if;
  return jsonb_build_object('ok', true, 'status', v_event.status);
end;
$$;

-- 4-7b. 主辦人取得專屬管理連結密鑰（舊活動沒有就現在產生）
create or replace function public.host_get_manage_token(
  p_event_code text,
  p_host_password text
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_event record;
  v_err text;
  v_token text;
begin
  select * into v_event from public.xmas_events where event_code = upper(trim(p_event_code));
  if v_event is null then
    raise exception '找不到這個活動代碼';
  end if;
  v_err := public._password_guard('host:' || v_event.id, trim(p_host_password) = v_event.host_password, 5, '主辦人密碼錯誤');
  if v_err is not null then
    return jsonb_build_object('error', v_err);
  end if;
  v_token := v_event.host_token;
  if v_token is null then
    v_token := encode(gen_random_bytes(12), 'hex');
    update public.xmas_events set host_token = v_token where id = v_event.id;
  end if;
  return jsonb_build_object('host_token', v_token);
end;
$$;

-- 4-7c. 用主辦人管理連結登入（回傳兩組密碼，前端沿用原本以密碼操作的流程）
create or replace function public.host_login_by_token(
  p_event_code text,
  p_host_token text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_event record;
  v_err text;
begin
  perform public._auto_draw_if_due(p_event_code);
  select * into v_event from public.xmas_events where event_code = upper(trim(p_event_code));
  if v_event is null or v_event.host_token is null or v_event.host_token <> lower(trim(p_host_token)) then
    raise exception '主辦人管理連結無效，請確認是否複製完整';
  end if;
  return jsonb_build_object(
    'event_code', v_event.event_code,
    'event_password', v_event.event_password,
    'host_password', v_event.host_password
  );
end;
$$;

-- 4-8. 主辦人調整許願截止日期
create or replace function public.host_update_deadline(
  p_event_code text,
  p_host_password text,
  p_deadline_at timestamptz
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_event record;
  v_err text;
begin
  select * into v_event from public.xmas_events where event_code = upper(trim(p_event_code));
  if v_event is null then
    raise exception '找不到這個活動代碼';
  end if;
  v_err := public._password_guard('host:' || v_event.id, trim(p_host_password) = v_event.host_password, 5, '主辦人密碼錯誤');
  if v_err is not null then
    return jsonb_build_object('error', v_err);
  end if;
  if v_event.status <> 'open' then
    raise exception '抽籤後無法更改許願截止時間';
  end if;

  update public.xmas_events set deadline_at = p_deadline_at where id = v_event.id;
  return jsonb_build_object('ok', true, 'deadline_at', p_deadline_at);
end;
$$;

-- 4-9. 主辦人抽籤前移除誤填參加者（防暴雷）
create or replace function public.host_delete_participant(
  p_event_code text,
  p_host_password text,
  p_participant_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_event record;
  v_err text;
begin
  select * into v_event from public.xmas_events where event_code = upper(trim(p_event_code));
  if v_event is null then
    raise exception '找不到這個活動代碼';
  end if;
  v_err := public._password_guard('host:' || v_event.id, trim(p_host_password) = v_event.host_password, 5, '主辦人密碼錯誤');
  if v_err is not null then
    return jsonb_build_object('error', v_err);
  end if;
  if v_event.status <> 'open' then
    raise exception '抽籤後無法移除名單';
  end if;
  delete from public.xmas_participants where id = p_participant_id and event_id = v_event.id;
  return jsonb_build_object('ok', true);
end;
$$;

-- 4-10. 主辦人手動提前抽籤（備援；截止後系統也會自動抽）
create or replace function public.host_run_draw(
  p_event_code text,
  p_host_password text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_event record;
  v_err text;
begin
  select * into v_event from public.xmas_events
  where event_code = upper(trim(p_event_code))
  for update;
  if v_event is null then
    raise exception '找不到這個活動代碼';
  end if;
  v_err := public._password_guard('host:' || v_event.id, trim(p_host_password) = v_event.host_password, 5, '主辦人密碼錯誤');
  if v_err is not null then
    return jsonb_build_object('error', v_err);
  end if;
  if v_event.status <> 'open' then
    raise exception '已經完成抽籤囉！';
  end if;

  perform public._draw_event(v_event.id);
  return jsonb_build_object('ok', true, 'status', 'drawn');
end;
$$;

-- 4-11. 主辦人於交換當天一鍵揭曉全部答案
create or replace function public.host_reveal_all(
  p_event_code text,
  p_host_password text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_event record;
  v_err text;
begin
  select * into v_event from public.xmas_events where event_code = upper(trim(p_event_code));
  if v_event is null then
    raise exception '找不到這個活動代碼';
  end if;
  v_err := public._password_guard('host:' || v_event.id, trim(p_host_password) = v_event.host_password, 5, '主辦人密碼錯誤');
  if v_err is not null then
    return jsonb_build_object('error', v_err);
  end if;
  if v_event.status <> 'drawn' then
    raise exception '請先完成抽籤再進行揭曉';
  end if;

  update public.xmas_events set status = 'revealed' where id = v_event.id;
  return jsonb_build_object('ok', true, 'status', 'revealed');
end;
$$;

-- 4-12. 揭曉牆（僅在 status = 'revealed' 時才回傳完整配對與願望）
create or replace function public.get_reveal_board(
  p_event_code text,
  p_password text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_event record;
  v_err text;
begin
  select * into v_event from public.xmas_events where event_code = upper(trim(p_event_code));
  if v_event is null then
    raise exception '活動代碼或密碼錯誤';
  end if;
  v_err := public._password_guard('event:' || v_event.id, trim(p_password) = v_event.event_password, 20, '活動代碼或密碼錯誤');
  if v_err is not null then
    return jsonb_build_object('error', v_err);
  end if;
  if v_event.status <> 'revealed' then
    return '[]'::jsonb;
  end if;

  return coalesce(
    (
      select jsonb_agg(
        jsonb_build_object(
          'giver_nickname', g.nickname,
          'receiver_nickname', r.nickname,
          'gift_name', r.gift_name,
          'zhuyin_hints', r.zhuyin_hints,
          'extra_hint', r.extra_hint
        )
        order by g.created_at asc
      )
      from public.xmas_participants g
      join public.xmas_participants r on r.id = g.assigned_to_id
      where g.event_id = v_event.id
    ),
    '[]'::jsonb
  );
end;
$$;

-- 5. 授權 anon 角色呼叫上述安全 RPC 函式（內部函式 _draw_event / _auto_draw_if_due 不開放）
revoke execute on function public._draw_event(uuid) from public, anon, authenticated;
revoke execute on function public._auto_draw_if_due(text) from public, anon, authenticated;
revoke execute on function public._purge_old_events() from public, anon, authenticated;
revoke execute on function public._recent_attempts(text, interval) from public, anon, authenticated;
revoke execute on function public._record_attempt(text) from public, anon, authenticated;
revoke execute on function public._password_guard(text, boolean, int, text) from public, anon, authenticated;
grant execute on function public.host_get_manage_token(text, text) to anon, authenticated;
grant execute on function public.host_login_by_token(text, text) to anon, authenticated;
grant execute on function public.create_event(text, timestamptz, text, text) to anon, authenticated;
grant execute on function public.verify_event_password(text, text) to anon, authenticated;
grant execute on function public.get_participant_names(text, text) to anon, authenticated;
grant execute on function public.submit_wish(text, text, text, text, text, jsonb, text) to anon, authenticated;
grant execute on function public.get_my_assignment(text, text, text, text) to anon, authenticated;
grant execute on function public.get_assignment_by_token(text, text) to anon, authenticated;
grant execute on function public.verify_host_password(text, text) to anon, authenticated;
grant execute on function public.host_update_deadline(text, text, timestamptz) to anon, authenticated;
grant execute on function public.host_delete_participant(text, text, uuid) to anon, authenticated;
grant execute on function public.host_run_draw(text, text) to anon, authenticated;
grant execute on function public.host_reveal_all(text, text) to anon, authenticated;
grant execute on function public.get_reveal_board(text, text) to anon, authenticated;
