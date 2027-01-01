-- «Поповнення»: один учасник дав гроші іншому (наперед, у борг чи повернув борг) — це запис у settlements.
-- 1) суму можна вказати в будь-якій валюті з курсом у групі (як у витратах);
-- 2) обидва учасники (і той, хто записав) отримують сповіщення в Telegram з новим балансом.
-- Скрипт можна виконувати повторно.

alter table public.settlements add column if not exists currency text references public.currencies (code);
alter table public.settlements add column if not exists original_amount bigint;
alter table public.settlements add column if not exists rate numeric(20, 8);
alter table public.settlements drop constraint if exists settlements_currency_check;
alter table public.settlements add constraint settlements_currency_check check (
  (currency is null and original_amount is null and rate is null)
  or (currency is not null and original_amount > 0 and original_amount <= 100000000000 and rate > 0)
);

-- Курс бере сама база (з налаштувань групи) і перевіряє, що сума перерахована правильно.
create or replace function private.settlement_rate()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  new.rate := private.expense_rate(new.group_id, new.amount, new.currency, new.original_amount, null);
  if new.rate is null then
    new.currency := null;
    new.original_amount := null;
  end if;
  return new;
end;
$$;
revoke execute on function private.settlement_rate() from public, anon, authenticated;

drop trigger if exists settlements_rate on public.settlements;
create trigger settlements_rate
  before insert on public.settlements
  for each row execute function private.settlement_rate();

-- Тексти для Telegram: тому, хто дав, тому, хто отримав, і тому, хто записав.
create or replace function private.telegram_settlement_messages(sid bigint)
returns table (chat_id bigint, text text)
language sql
stable
security definer
set search_path = ''
as $$
  select l.chat_id,
         case when l.user_id = s.created_by then '✅ <b>Ви записали поповнення</b> · '
              when l.user_id = s.to_user then '💵 <b>Вам дали гроші</b> · '
              else '💵 <b>Ваше поповнення</b> · ' end ||
         private.telegram_html(g.name) || chr(10) || chr(10) ||
         '👤 <b>' || private.telegram_html(giver.name) || '</b> → <b>' || private.telegram_html(taker.name) || '</b>' || chr(10) ||
         '💰 <b>' || private.telegram_money(s.amount, g.currency) || '</b>' ||
         case when s.currency is not null
              then ' <i>(' || private.telegram_money(s.original_amount, s.currency) || ')</i>' else '' end || chr(10) ||
         case when l.user_id <> s.created_by and s.created_by not in (s.from_user, s.to_user)
              then '✍️ Записав(ла): ' || private.telegram_html(author.name) || chr(10) else '' end ||
         '📅 ' || to_char(s.date, 'DD.MM.YYYY') || chr(10) ||
         case when nullif(trim(s.note), '') is not null then '💬 <i>' || private.telegram_html(trim(s.note)) || '</i>' || chr(10) else '' end ||
         chr(10) ||
         private.telegram_balance_line(private.member_balance(s.group_id, l.user_id), g.currency)
  from public.settlements s
  join public.groups g on g.id = s.group_id
  join public.profiles giver on giver.id = s.from_user
  join public.profiles taker on taker.id = s.to_user
  join public.profiles author on author.id = s.created_by
  join private.telegram_links l on l.user_id in (s.from_user, s.to_user, s.created_by)
  where s.id = sid;
$$;
revoke execute on function private.telegram_settlement_messages(bigint) from public, anon, authenticated;

create or replace function private.telegram_notify_settlement()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  bot record;
  m record;
begin
  if not exists (select 1 from pg_namespace where nspname = 'net') then
    return null;
  end if;
  select * into bot from private.telegram_bot;
  if bot.token is null then
    return null;
  end if;
  for m in select * from private.telegram_settlement_messages(new.id) loop
    perform net.http_post(
      url := 'https://api.telegram.org/bot' || bot.token || '/sendMessage',
      body := jsonb_build_object('chat_id', m.chat_id, 'text', m.text, 'parse_mode', 'HTML',
                                 'reply_markup', jsonb_build_object('inline_keyboard', jsonb_build_array(jsonb_build_array(
                                   jsonb_build_object('text', '📂 Відкрити групу', 'url', rtrim(bot.site_url, '/') || '/#/groups/' || new.group_id)))),
                                 'link_preview_options', jsonb_build_object('is_disabled', true)),
      headers := '{"Content-Type": "application/json"}'::jsonb
    );
  end loop;
  return null;
exception when others then
  raise warning 'Telegram: не вдалося повідомити про поповнення: %', sqlerrm;
  return null; -- сповіщення не повинні заважати запису
end;
$$;
revoke execute on function private.telegram_notify_settlement() from public, anon, authenticated;

drop trigger if exists settlements_telegram on public.settlements;
create trigger settlements_telegram
  after insert on public.settlements
  for each row execute function private.telegram_notify_settlement();
