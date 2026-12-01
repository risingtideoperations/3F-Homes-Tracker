-- 020: email Rob's Claude the open Missing-info questions when the list changes (n8n "3F Flips — Questions to Rob").
create or replace function flips.rob_questions_due() returns table(subject text, body text, hash text)
language plpgsql security definer set search_path = '' as $fn$
declare h text; b text; n int; last text;
begin
  select md5(coalesce(string_agg(g.address || '|' || (m->>'field'), ';' order by g.address, m->>'field'), '')), count(*)
    into h, n
  from flips.gaps g cross join lateral jsonb_array_elements(g.missing) m;
  select value into last from flips.sync_state where key = 'rob_questions_hash';
  if n = 0 or h is not distinct from last then return; end if;
  select string_agg(x.block, E'\n\n' order by x.stage_no, x.address) into b
  from (select g.stage_no, g.address,
               g.address || ' (' || g.stage || ')' || E'\n' ||
               (select string_agg('- ' || (m->>'field') || ': ' || (m->>'why'), E'\n') from jsonb_array_elements(g.missing) m) as block
        from flips.gaps g where g.missing_count > 0) x;
  return query select
    '3F TRACKER QUESTIONS ' || to_char(now() at time zone 'America/Chicago', 'FMMM/FMDD/YYYY'),
    'The 3F Flip Tracker is missing ' || n || ' item' || case when n = 1 then '' else 's' end || '. Each line is field: what is needed.' || E'\n\n' || b || E'\n\n' ||
    'How to answer: email risingtideoperations@gmail.com with a subject starting "3F UPDATE" and one json block, in this shape (example values only)' || E'\n' ||
    '{"houses":[{"address":"123 Example St","sale_close_date":"2027-01-15","est_sell_closing_costs":1850}]}' || E'\n' ||
    'Send only what you know. Dates are YYYY-MM-DD, numbers plain. Cost items go in "costs" (the full list for that house). ' ||
    'as_is_price is the as-is list price; target_sale_price is the after-rehab price. ' ||
    'This list is sent only when it changes. It is the same list as the Missing info tab and the agent feed.',
    h;
end $fn$;

create or replace function flips.rob_questions_mark(h text) returns void
language sql security definer set search_path = '' as $fn$
  insert into flips.sync_state(key, value, updated_at) values ('rob_questions_hash', h, now())
  on conflict (key) do update set value = excluded.value, updated_at = now();
$fn$;

revoke all on function flips.rob_questions_due() from public, anon, authenticated;
revoke all on function flips.rob_questions_mark(text) from public, anon, authenticated;
