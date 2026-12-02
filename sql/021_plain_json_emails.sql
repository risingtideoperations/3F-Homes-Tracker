-- 021: read plain (unfenced) JSON emails as sent instead of through the AI reader; acquisition_fee answer field.
alter table flips.houses add column if not exists acquisition_fee numeric;
create or replace function flips.apply_update(p jsonb) returns jsonb language plpgsql security definer set search_path = '' as $fn$
declare
  st text := coalesce(p->>'status', 'parsed');
  h jsonb; hid bigint; n int := 0; ids bigint[] := '{}'; first_note text;
  rawj jsonb; stg text; cur_stage text; clr text[]; warn jsonb := '[]'; k text;
  stages text[] := array['Under Contract','Closed','Make-Ready','Listed As-Is','Renovating','Listed','Sale Pending','Sold'];
  known text[] := array['address','stage','note','costs','sale_splits','remove','clear','purchase_price','purchase_close_date',
    'loan_amount','lender','earnest_money_paid','est_buy_closing_costs','cash_to_close','funded','reno_scope','reno_start_date',
    'reno_end_date','target_sale_price','as_is_price','list_date','sale_contract_date','sale_close_date','sale_price','loan_payoff',
    'est_sell_closing_costs','other_costs','acquisition_fee'];
  clearable text[] := array['sale_contract_date','sale_close_date','sale_price','list_date','reno_start_date','reno_end_date',
    'target_sale_price','as_is_price','loan_payoff','cash_to_close','funded','purchase_close_date'];
begin
  if exists (select 1 from flips.updates where source_email_id = p->>'email_id') then
    return jsonb_build_object('ok', true, 'skipped', 'already processed');
  end if;

  -- An email with plain JSON but no ```json fence used to go through the AI reader, which drops fields it does not
  -- know and rewrites notes. If the raw text holds valid {"houses":[...]} JSON, use it as sent.
  if st = 'parsed_ai' then
    begin
      rawj := (substring(regexp_replace(coalesce(p->>'raw_text', ''), E'[\\r\\n\\t]+', ' ', 'g') from '\{.*\}'))::jsonb;
      if jsonb_typeof(rawj->'houses') = 'array' then
        p := jsonb_set(p, '{parsed}', rawj); st := 'parsed';
      end if;
    exception when others then null;
    end;
  end if;

  if st in ('parsed','parsed_ai') and jsonb_typeof(p->'parsed'->'houses') = 'array' then
    begin
      for h in select * from jsonb_array_elements(p->'parsed'->'houses') loop
        if nullif(btrim(h->>'address'), '') is null then continue; end if;
        for k in select jsonb_object_keys(h) loop
          if not (k = any(known)) then warn := warn || jsonb_build_object('address', h->>'address', 'warning', 'ignored field: ' || k); end if;
        end loop;
        -- Case-insensitive stage names ("Make Ready", "listed as-is"); anything else is reported, not guessed.
        stg := (select s from unnest(stages) s where lower(regexp_replace(s, '[^A-Za-z]', '', 'g')) = lower(regexp_replace(coalesce(h->>'stage',''), '[^A-Za-z]', '', 'g')));
        if nullif(h->>'stage','') is not null and stg is null and h->>'stage' not ilike 'cancel%' then
          warn := warn || jsonb_build_object('address', h->>'address', 'warning', 'unknown stage: ' || (h->>'stage'));
        end if;
        hid := flips.find_house(h->>'address');
        if hid is not null and not exists (select 1 from flips.houses where id = hid and lower(address) = lower(btrim(h->>'address'))) then
          warn := warn || jsonb_build_object('address', h->>'address', 'warning',
                    'matched to ' || (select address from flips.houses where id = hid));
        end if;
        -- Cancelled contracts come off the tracker ("stage":"Cancelled", "remove":true, or a "remove from tracker" note).
        if h->>'stage' ilike 'cancel%' or h->>'remove' = 'true' or h->>'note' ilike '%remove from tracker%' then
          if hid is not null then
            insert into flips.qb_job_ignore(qb_customer, reason)
            select distinct qb_customer, 'house removed: ' || (h->>'address') from flips.costs
            where house_id = hid and source = 'quickbooks' and qb_customer is not null
            on conflict do nothing;
            delete from flips.snapshots where house_id = hid;
            delete from flips.costs where house_id = hid and source = 'rob';
            update flips.costs set house_id = null where house_id = hid;
            update flips.updates set house_id = null where house_id = hid;
            delete from flips.houses where id = hid;
            warn := warn || jsonb_build_object('address', h->>'address', 'warning', 'removed from tracker');
            n := n + 1;
          end if;
          continue;
        end if;
        if hid is null then
          if stg is not null and stg <> 'Under Contract' then
            warn := warn || jsonb_build_object('address', h->>'address', 'warning', 'address not matched; not added (stage ' || stg || ')');
            continue;
          end if;
          insert into flips.houses(address, stage) values (btrim(h->>'address'), coalesce(stg, 'Under Contract'))
          returning id into hid;
          warn := warn || jsonb_build_object('address', h->>'address', 'warning', 'new house added');
        end if;
        select stage into cur_stage from flips.houses where id = hid;
        clr := array(select jsonb_array_elements_text(case when jsonb_typeof(h->'clear') = 'array' then h->'clear' else '[]' end)
                     intersect select unnest(clearable));
        -- Back to a listing from Sale Pending: the old sale dates are no longer true.
        if stg in ('Listed','Listed As-Is') and cur_stage = 'Sale Pending' then
          clr := clr || array['sale_contract_date','sale_close_date'];
        end if;
        -- Into Renovating: the as-is listing date is over. Without this the old date shows as the relist date later.
        if stg = 'Renovating' and cur_stage is distinct from 'Renovating' and flips.dt(h->>'list_date') is null then
          clr := clr || array['list_date'];
        end if;
        update flips.houses set
          stage                  = coalesce(stg, stage),
          purchase_price         = coalesce(flips.num(h->>'purchase_price'), purchase_price),
          purchase_close_date    = case when 'purchase_close_date' = any(clr) then null else coalesce(flips.dt(h->>'purchase_close_date'), purchase_close_date) end,
          funding_alert_sent_at  = case when flips.dt(h->>'purchase_close_date') is distinct from purchase_close_date
                                         and flips.dt(h->>'purchase_close_date') is not null then null else funding_alert_sent_at end,
          loan_amount            = coalesce(flips.num(h->>'loan_amount'), loan_amount),
          lender                 = coalesce(nullif(btrim(h->>'lender'), ''), lender),
          earnest_money_paid     = coalesce(flips.num(h->>'earnest_money_paid'), earnest_money_paid),
          est_buy_closing_costs  = coalesce(flips.num(h->>'est_buy_closing_costs'), est_buy_closing_costs),
          cash_to_close          = case when 'cash_to_close' = any(clr) then null else coalesce(flips.num(h->>'cash_to_close'), cash_to_close) end,
          funded                 = case when 'funded' = any(clr) then null else coalesce((case when h->>'funded' in ('true','false') then (h->>'funded')::boolean end), funded) end,
          reno_scope             = coalesce(flips.num(h->>'reno_scope'), reno_scope),
          reno_start_date        = case when 'reno_start_date' = any(clr) then null else coalesce(flips.dt(h->>'reno_start_date'), reno_start_date) end,
          reno_end_date          = case when 'reno_end_date' = any(clr) then null else coalesce(flips.dt(h->>'reno_end_date'), reno_end_date) end,
          target_sale_price      = case when 'target_sale_price' = any(clr) then null else coalesce(flips.num(h->>'target_sale_price'), target_sale_price) end,
          as_is_price            = case when 'as_is_price' = any(clr) then null else coalesce(flips.num(h->>'as_is_price'), as_is_price) end,
          list_date              = case when 'list_date' = any(clr) then null else coalesce(flips.dt(h->>'list_date'), list_date) end,
          sale_contract_date     = case when 'sale_contract_date' = any(clr) and flips.dt(h->>'sale_contract_date') is null then null else coalesce(flips.dt(h->>'sale_contract_date'), sale_contract_date) end,
          sale_close_date        = case when 'sale_close_date' = any(clr) and flips.dt(h->>'sale_close_date') is null then null else coalesce(flips.dt(h->>'sale_close_date'), sale_close_date) end,
          sale_price             = case when 'sale_price' = any(clr) then null else coalesce(flips.num(h->>'sale_price'), sale_price) end,
          loan_payoff            = case when 'loan_payoff' = any(clr) then null else coalesce(flips.num(h->>'loan_payoff'), loan_payoff) end,
          est_sell_closing_costs = coalesce(flips.num(h->>'est_sell_closing_costs'), est_sell_closing_costs),
          other_costs            = coalesce(flips.num(h->>'other_costs'), other_costs),
          acquisition_fee        = coalesce(flips.num(h->>'acquisition_fee'), acquisition_fee),
          notes                  = coalesce(nullif(btrim(h->>'note'), ''), notes),
          updated_at             = now()
        where id = hid;
        if flips.num(h->>'acquisition_fee') > 0 then
          warn := warn || jsonb_build_object('address', h->>'address', 'warning',
                    'acquisition_fee noted but not counted in profit: it must also be a "costs" row with category other');
        end if;
        n := n + 1; ids := ids || hid;
        first_note := coalesce(first_note, nullif(btrim(h->>'note'), ''));
      end loop;
      perform flips.apply_splits(p);
      perform flips.apply_rob_costs(p);
    exception when others then
      insert into flips.updates(source_email_id, received_at, raw_text, parsed, note, status, warnings)
      values (p->>'email_id', coalesce((p->>'received_at')::timestamptz, now()), p->>'raw_text', p->'parsed',
              'Error: ' || sqlerrm, 'error', warn);
      return jsonb_build_object('ok', false, 'status', 'error', 'error', sqlerrm);
    end;
    if n = 0 then st := 'unparsed'; end if;
  elsif st not in ('error') then
    st := 'unparsed';
  end if;

  insert into flips.updates(house_id, source_email_id, received_at, raw_text, parsed, note, status, warnings)
  values (case when array_length(ids,1) = 1 then ids[1] end, p->>'email_id',
          coalesce((p->>'received_at')::timestamptz, now()), p->>'raw_text', p->'parsed',
          coalesce(first_note, p->>'error'), st, nullif(warn, '[]'::jsonb));
  perform flips.rematch_costs();
  return jsonb_build_object('ok', st in ('parsed','parsed_ai'), 'status', st, 'houses', n, 'warnings', warn);
end $fn$;

create or replace view flips.gaps with (security_invoker = true) as
with h as (
  select c.*, hh.as_is_price, hh.acquisition_fee,
         (select count(*) from flips.costs k where k.house_id = c.id and k.source = 'rob') as rob_cost_rows,
         (select count(*) from flips.costs k where k.house_id = c.id and k.source = 'rob' and k.category = 'other') as rob_fee_rows,
         (select max(k.txn_date) from flips.costs k where k.house_id = c.id and k.source = 'rob' and k.category = 'holding') as carrying_thru,
         (select count(*) from flips.costs k where k.house_id = c.id and k.source = 'rob' and k.category = 'holding') as rob_holding_rows
  from flips.house_calc c join flips.houses hh on hh.id = c.id
), f as (
  select h_1.id, h_1.address, h_1.stage, x.field, x.why
  from h h_1
  cross join lateral (values
    ('purchase_price', h_1.purchase_price is null, 'needed for every number'),
    ('purchase_close_date', h_1.purchase_close_date is null, 'drives the closing countdown and cash schedule'),
    ('funded', h_1.stage = 'Under Contract' and h_1.funded is null, 'true/false: is the cash to close in place?'),
    ('loan_amount', h_1.stage <> 'Sold' and h_1.loan_amount is null, 'loan amount, or 0 if it is a cash buy'),
    ('est_buy_closing_costs', h_1.est_buy_closing_costs is null,
      case when h_1.cash_to_close is not null and h_1.purchase_price is not null
                and h_1.lender ilike 'rising tide%'
           then 'buy-side closing costs. Cash to close was $' || to_char(h_1.cash_to_close, 'FM999,999,990') || ' on a $' || to_char(h_1.purchase_price, 'FM999,999,990')
                || ' price: is it the $' || to_char(h_1.cash_to_close + coalesce(h_1.earnest_money_paid, 0) - h_1.purchase_price, 'FM999,999,990') || ' difference'
                || case when h_1.earnest_money_paid is null then ' (plus any earnest money paid earlier)' else '' end || '? Profit is overstated until this is in.'
           else 'buy-side closing costs (0 if none)' end),
    ('reno_scope', h_1.stage <> 'Sold' and h_1.reno_scope is null, 'reno budget; without it there is no over/under-budget check'),
    ('reno_scope', h_1.stage not in ('Sale Pending','Sold') and h_1.reno_scope > 0 and h_1.reno_spent > h_1.reno_scope * 1.10,
      'QuickBooks shows $' || to_char(h_1.reno_spent, 'FM999,999,990') || ' spent against a $' || to_char(h_1.reno_scope, 'FM999,999,990') || ' budget: send the current full rehab budget'),
    ('reno_start_date', h_1.stage = 'Renovating' and h_1.reno_start_date is null, 'spreads the remaining reno budget over the cash schedule'),
    ('reno_end_date', h_1.stage = 'Renovating' and h_1.reno_end_date is null, 'planned reno completion date; until it is in, this rehab is missing from the cash schedule'),
    ('target_sale_price', h_1.stage <> 'Sold' and h_1.target_sale_price is null, 'expected sale or list price; without it profit is blank'),
    ('target_sale_price', h_1.stage in ('Renovating','Listed') and h_1.target_sale_price is not null and h_1.profit < 0,
      'shows a loss at a $' || to_char(h_1.target_sale_price, 'FM999,999,990') || ' sale price: send the after-rehab list price as target_sale_price'),
    ('as_is_price', h_1.stage = 'Listed As-Is' and h_1.as_is_price is null,
      'as-is list price (send as as_is_price). Profit then counts only what has been spent, not the full rehab budget'),
    ('list_date', h_1.stage in ('Listed As-Is','Listed','Sale Pending') and h_1.list_date is null, 'date it went on the market'),
    ('sale_contract_date', h_1.stage = 'Sale Pending' and h_1.sale_contract_date is null, 'date the sale went under contract'),
    ('sale_close_date', h_1.stage in ('Sale Pending','Sold') and h_1.sale_close_date is null, 'sale closing date; until it is in, the sale proceeds are missing from the cash schedule'),
    ('sale_price', h_1.stage = 'Sold' and h_1.sale_price is null, 'final sale price'),
    ('est_sell_closing_costs', h_1.stage in ('Sale Pending','Sold') and h_1.est_sell_closing_costs is null, 'seller title/closing fees and seller-paid buyer costs (not commissions)'),
    ('loan_payoff', h_1.stage in ('Sale Pending','Sold') and h_1.loan_payoff is null and coalesce(h_1.loan_amount, 0) > 0 and coalesce(h_1.lender, '') not ilike 'rising tide%', 'loan payoff at sale'),
    ('sale_splits', h_1.sale_splits is null, 'who takes what from the sale'),
    ('costs', h_1.stage not in ('Under Contract','Sold') and h_1.rob_cost_rows = 0,
      'no Rent Manager cost list yet: send "costs" with buyer closing costs, acquisition fee and carrying costs. Profit is overstated until then'),
    ('acquisition_fee', h_1.stage not in ('Under Contract','Sold') and h_1.rob_cost_rows > 0 and h_1.rob_fee_rows = 0 and h_1.acquisition_fee is null,
      'no acquisition fee in the cost list: add it to "costs" as a category other row, or send "acquisition_fee": 0 if there is none'),
    ('carrying_costs', h_1.stage not in ('Under Contract','Sold') and h_1.rob_cost_rows > 0 and (h_1.carrying_thru is null or h_1.carrying_thru < current_date - 14),
      case when h_1.rob_holding_rows = 0 then 'no carrying costs in the cost list: send the total to date'
           when h_1.carrying_thru is null then 'the carrying cost row has no date: send it with the date it runs through'
           else 'carrying costs only go through ' || to_char(h_1.carrying_thru, 'FMMM/FMDD/YYYY') || ': send the current total' end),
    ('stage', h_1.stage in ('Listed As-Is','Listed') and h_1.notes ilike '%under contract%' and h_1.sale_contract_date is null,
      'the note says it is under contract: send stage Sale Pending with the contract price, sale_contract_date and sale_close_date'),
    ('stage', h_1.stage in ('Closed','Make-Ready') and h_1.list_date is not null, 'list date is set but the stage is still make-ready: is it Listed As-Is?'),
    ('sale_close_date', h_1.stage <> 'Sold' and h_1.sale_close_date < current_date,
      'sale closing date has passed: did it sell, move, or fall through? (send "clear":["sale_close_date","sale_contract_date"] if it fell through)')
  ) x(field, missing, why)
  where x.missing
)
select id, address, stage, stage_no,
  coalesce((select jsonb_agg(jsonb_build_object('field', f.field, 'why', f.why)) from f where f.id = h.id), '[]'::jsonb) as missing,
  (select count(*) from f where f.id = h.id) as missing_count
from h;

